import AVFoundation
import CoreFoundation
import CoreText
import Darwin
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
    private static var backdrop: MiniPlayerNativeBackdrop?
    private static var displayLink: CADisplayLink?
    private static var appliedTransform: CGAffineTransform?
    private static var changingVisibility = false
    private static weak var coveringPlayer: UIViewController?
    private static var suspendedForPlayer = false
    private static var playerPan: MiniPlayerStartupPan?
    private static var observesNativeVisibility = false
    private static var nativeWantsHidden = true
    private static var nativeLayoutReadyLastFrame = false
    private static var canResume = false
    private static var samplingStarted = false
    private static var finished = false

    static func activate() {
        guard supportedBuild, NSClassFromString(MiniPlayerStartupBarHook.targetName) != nil else { return }
        _ = startedAt
        MiniPlayerLocalRoute.install()
        MiniPlayerStartupResumeGroup().activate()
        if NSClassFromString(MiniPlayerStartupCoverHook.targetName) != nil {
            MiniPlayerStartupCoverGroup().activate()
        }
        if let cls = NSClassFromString(MiniPlayerStartupPagerHook.targetName),
           cls is UICollectionView.Type {
            MiniPlayerStartupPagerGroup().activate()
        }
        MiniPlayerStableOutputHooks().activate()
        if UserDefaults.debugLoggingEnabled { MiniPlayerConnectTapTraceHooks().activate() }
    }

    static func observeNativePlayer(_ observable: AnyObject) {
        guard supportedBuild, let nativePlayer = observable as? NSObject else { return }
        DispatchQueue.main.async {
            player = nativePlayer
        }
    }

    static func observePlayerState(_ state: AnyObject) {
        guard supportedBuild else { return }
        let nativeState = state as? NSObject
        let launching = withinLaunchWindow
        let allowed = launching && (nativeState.map(permitsResume(_:)) ?? false)
        DispatchQueue.main.async {
            if launching { canResume = allowed }
            MiniPlayerStableOutput.observe(nativeState, duringLaunch: launching)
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
        MiniPlayerStartupTrace.start(on: view)
        sampleBar()
    }

    fileprivate static func sampleBar() {
        guard !finished, playerPan == nil else { return }
        guard let bar, let window = bar.window else {
            finish()
            return
        }
        if suspendedForPlayer {
            if coveringPlayer?.viewIfLoaded?.window === window {
                if withinLaunchWindow { scheduleSample() }
                else { finish(handedOff: true, refreshGlass: false) }
            } else { resumeAfterPlayer() }
            return
        }
        if !withinLaunchWindow {
            guard temporarilyRevealedView != nil else {
                finish()
                return
            }
            stopDisplayLink()
            playTarget?.removeFromSuperview()
        }
        guard UIApplication.shared.applicationState == .active,
              window.rootViewController?.presentedViewController == nil else {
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
            guard prepareGlass(for: bar), prepareNativeBackdrop(for: bar, tabs: tabs) else {
                restoreTranslation()
                return
            }
            MiniPlayerStableOutput.prepare(in: bar, play: originalPlayView(in: bar))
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

        installResumeTarget(in: bar)
        startDisplayLink()
        writeDebugLog("[MiniPlayerStartup] original_bar_shown_early")
    }

    private static func installResumeTarget(in bar: UIView) {
        guard canResume, withinLaunchWindow, playTarget == nil,
              let play = originalPlayView(in: bar) else { return }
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

    private static func startDisplayLink() {
        let ticker = MiniPlayerStartupTicker()
        let link = CADisplayLink(target: ticker, selector: #selector(MiniPlayerStartupTicker.tick))
        displayLink = link
        link.add(to: .main, forMode: .common)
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
            _ = prepareNativeBackdrop(for: bar, tabs: tabs)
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

    private static func prepareNativeBackdrop(for bar: UIView, tabs: UIView) -> Bool {
        guard let native = backdrop ?? MiniPlayerNativeBackdrop(tabs: tabs) else { return false }
        backdrop = native
        return native.prepare(barHeight: bar.bounds.height)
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

    fileprivate static func isVisible(_ view: UIView, in window: UIWindow, usePresentation: Bool = true) -> Bool {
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

    // A tap can open the player without entering the interactive pan path.
    // Stop lifting its source behind Spotify's transition snapshot.
    fileprivate static func playerAppeared(_ owner: UIViewController) {
        guard !finished, !suspendedForPlayer, playerPan == nil, withinLaunchWindow,
              let wrapper = temporarilyRevealedView, let window = bar?.window,
              let view = owner.viewIfLoaded, view.window === window,
              view.convert(view.bounds, to: window).height >= window.bounds.height * 0.8 else { return }
        guard nativeWantsHidden else {
            finish(handedOff: true, refreshGlass: false)
            return
        }
        coveringPlayer = owner
        suspendedForPlayer = true
        nativeLayoutReadyLastFrame = false
        playTarget?.removeFromSuperview()
        playTarget = nil
        UIView.performWithoutAnimation {
            changingVisibility = true
            wrapper.isHidden = true
            changingVisibility = false
            restoreTranslation()
        }
        stopDisplayLink()
        scheduleSample()
        MiniPlayerStartupTrace.logConnect("compact_suspended_for_player")
    }

    fileprivate static func playerDisappeared(_ owner: UIViewController) {
        if coveringPlayer === owner { resumeAfterPlayer() }
    }

    private static func resumeAfterPlayer() {
        guard suspendedForPlayer, !finished else { return }
        suspendedForPlayer = false
        coveringPlayer = nil
        guard let wrapper = temporarilyRevealedView, let bar, let window = bar.window,
              bar.isDescendant(of: wrapper) else { finish(); return }
        UIView.performWithoutAnimation {
            updateRevealedBar(bar, in: window)
            guard !finished else { return }
            changingVisibility = true
            wrapper.isHidden = false
            changingVisibility = false
        }
        guard !finished else { return }
        installResumeTarget(in: bar)
        startDisplayLink()
        MiniPlayerStartupTrace.logConnect("compact_resumed_after_player")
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
            if Thread.isMainThread, !changingVisibility, target === playerPan?.wrapper {
                playerPan?.observeVisibilityRequest(hidden)
            }
            if Thread.isMainThread, !changingVisibility, target === temporarilyRevealedView {
                if nativeWantsHidden && !hidden {
                    writeDebugLog("[MiniPlayerStartup] native_bar_reveal_requested")
                }
                nativeWantsHidden = hidden
                if suspendedForPlayer {
                    if !hidden { finish(handedOff: true, refreshGlass: false) }
                } else if hidden, playerPan == nil {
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

    fileprivate static func beginPlayerPan(_ pan: UIPanGestureRecognizer) -> Bool {
        guard !finished, playerPan == nil, let wrapper = temporarilyRevealedView,
              pan.state == .began || pan.state == .changed,
              let bar, let window = bar.window, pan.view?.window === window else { return false }
        let translation = pan.translation(in: window)
        let location = pan.location(in: window)
        let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        let frame: CGRect
        if let layer = bar.layer.presentation(), let root = window.layer.presentation() {
            frame = layer.convert(layer.bounds, to: root)
        } else {
            frame = bar.convert(bar.bounds, to: window)
        }
        guard frame.insetBy(dx: -8, dy: -8).contains(start) else { return false }

        // Leave the bar in place for Spotify's first transition sample, but let
        // Spotify's visibility requests take effect before that sample is drawn.
        playerPan = MiniPlayerStartupPan(gesture: pan, bar: bar, wrapper: wrapper,
                                         window: window, restingFrame: frame, startY: start.y)
        playerPan?.record("begin")
        stopDisplayLink()
        playTarget?.removeFromSuperview()
        playTarget = nil
        return true
    }

    fileprivate static func endPlayerPanHandoff() {
        UIView.performWithoutAnimation { restoreTranslation() }
        writeDebugLog("[MiniPlayerStartup] original_bar_player_pan_started")
        playerPan?.start()
    }

    fileprivate static func observePlayerPan(_ gesture: UIPanGestureRecognizer) {
        guard let playerPan, playerPan.gesture === gesture else { return }
        playerPan.observeTransition(from: controller)
    }

    fileprivate static func endPlayerPan(_ pan: MiniPlayerStartupPan, returnedToCompact: Bool, reason: String) {
        guard playerPan === pan else { return }
        playerPan = nil
        pan.finish(reason: reason)

        guard returnedToCompact, withinLaunchWindow,
              UIApplication.shared.applicationState == .active,
              let wrapper = temporarilyRevealedView, let bar, let window = bar.window,
              bar.isDescendant(of: wrapper) else {
            finish(handedOff: true, refreshGlass: false)
            return
        }
        nativeLayoutReadyLastFrame = false
        UIView.performWithoutAnimation {
            updateRevealedBar(bar, in: window)
            if wrapper.isHidden {
                nativeWantsHidden = true
                changingVisibility = true
                wrapper.isHidden = false
                changingVisibility = false
            }
        }
        installResumeTarget(in: bar)
        startDisplayLink()
        writeDebugLog("[MiniPlayerStartup] original_bar_restored_after_pan")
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

    private static func finish(handedOff: Bool = false, restoreHidden: Bool = false, refreshGlass: Bool = true) {
        suspendedForPlayer = false
        coveringPlayer = nil
        finished = true
        let view = temporarilyRevealedView
        temporarilyRevealedView = nil
        stopDisplayLink()
        playTarget?.removeFromSuperview()
        UIView.performWithoutAnimation {
            restoreTranslation()
            if restoreHidden { view?.isHidden = true }
            if refreshGlass, let bar, view != nil { _ = prepareGlass(for: bar) }
            if !handedOff { backdrop?.restore() }
        }
        backdrop = nil
        if view != nil {
            writeDebugLog("[MiniPlayerStartup] \(handedOff ? "original_bar_handoff" : "early_bar_ended")")
        }
    }
}

private final class MiniPlayerStartupPan: NSObject {
    weak var gesture: UIPanGestureRecognizer?
    weak var wrapper: UIView?
    private weak var bar: UIView?
    private weak var window: UIWindow?
    private let restingFrame: CGRect
    private let startY: CGFloat
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private let mask = CALayer()
    private var previousMask: CALayer?
    private var hasMaskedBar = false
    private weak var suppressedGlassPane: UIVisualEffectView?
    private var sourceWasHidden = false
    private var observingTransition = false
    private var gestureEnded = false
    private var link: CADisplayLink?
    private var lastSnapshot: String?
    private var lastSampleAt: TimeInterval = 0

    init(gesture: UIPanGestureRecognizer, bar: UIView, wrapper: UIView,
         window: UIWindow, restingFrame: CGRect, startY: CGFloat) {
        self.gesture = gesture
        self.bar = bar
        self.wrapper = wrapper
        self.window = window
        self.restingFrame = restingFrame
        self.startY = startY
    }

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(tick))
        self.link = link
        link.add(to: .main, forMode: .common)
        tick()
    }

    func observeVisibilityRequest(_ hidden: Bool) {
        if hidden { sourceWasHidden = true }
        record("visibility requested_hidden=\(hidden) source_hidden=\(wrapper?.isHidden ?? true)")
    }

    func observeTransition(from owner: UIViewController?) {
        guard !gestureEnded, let gesture, let window else { return }
        if !observingTransition {
            let root = window.rootViewController
            let coordinators = [root?.presentedViewController?.transitionCoordinator,
                                owner?.transitionCoordinator, root?.transitionCoordinator]
            if let coordinator = coordinators.compactMap({ $0 }).first(where: { $0.initiallyInteractive }) {
                observingTransition = coordinator.animate(alongsideTransition: nil, completion: { [weak self] context in
                    guard let self else { return }
                    MiniPlayerStartupResume.endPlayerPan(self, returnedToCompact: context.isCancelled,
                                                         reason: context.isCancelled ? "transition_cancelled" : "player_opened")
                })
            }
        }

        switch gesture.state {
        case .ended, .cancelled, .failed:
            gestureEnded = true
            guard !observingTransition else { return }
            let cancelled = gesture.state == .cancelled || gesture.state == .failed
            let offset = gesture.location(in: window).y - startY
            let upwardVelocity = -gesture.velocity(in: window).y
            let returnedNearStart = offset >= -restingFrame.height / 2 && upwardVelocity <= 120
            // Some Spotify transitions expose no UIKit coordinator. Only
            // recover a cancelled gesture or a release back near the bar.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                let compact = window.rootViewController?.presentedViewController == nil
                MiniPlayerStartupResume.endPlayerPan(self,
                                                     returnedToCompact: compact && (cancelled || returnedNearStart),
                                                     reason: "gesture_end offset=\(offset) upward_velocity=\(upwardVelocity)")
            }
        default:
            break
        }
    }

    @objc private func tick() {
        guard let gesture, let bar, let window, bar.window === window,
              UIApplication.shared.applicationState == .active else {
            MiniPlayerStartupResume.endPlayerPan(self, returnedToCompact: false, reason: "inactive")
            return
        }
        if !gestureEnded, gesture.state != .began, gesture.state != .changed {
            MiniPlayerStartupResume.endPlayerPan(self, returnedToCompact: false, reason: "gesture_interrupted")
            return
        }

        let isVisible = MiniPlayerStartupResume.isVisible(bar, in: window)
        if !isVisible { sourceWasHidden = true }
        let frame = visibleFrame(bar, in: window)
        // Only conceal the original compact bar after Spotify has taken it
        // out of view and it reappears in the stationary slot during the pan.
        let returnedToSlot = isVisible && sourceWasHidden
            && frame.midY >= restingFrame.midY - 8
            && frame.intersects(window.bounds)
        if returnedToSlot != hasMaskedBar {
            setBarMasked(returnedToSlot)
            record("stationary_source suppressed=\(returnedToSlot) frame=\(NSCoder.string(for: frame))")
        }

        updateGlassSuppression(for: returnedToSlot ? bar : nil)

        let now = ProcessInfo.processInfo.systemUptime
        if UserDefaults.debugLoggingEnabled, now - lastSampleAt >= 0.15 {
            lastSampleAt = now
            recordSnapshot(in: window)
        }
    }

    func finish(reason: String) {
        link?.invalidate()
        link = nil
        setBarMasked(false)
        updateGlassSuppression(for: nil)
        record("end reason=\(reason) source_was_hidden=\(sourceWasHidden)")
        if UserDefaults.debugLoggingEnabled, let window { recordSnapshot(in: window) }
    }

    private func setBarMasked(_ masked: Bool) {
        guard let bar, masked != hasMaskedBar else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if masked {
            previousMask = bar.layer.mask
            bar.layer.mask = mask
        } else {
            if bar.layer.mask === mask { bar.layer.mask = previousMask }
            previousMask = nil
        }
        CATransaction.commit()
        hasMaskedBar = masked
    }

    private func updateGlassSuppression(for bar: UIView?) {
        let currentPane: UIVisualEffectView?
        if #available(iOS 26.0, *), let bar {
            currentPane = GlassNowPlayingBar.separatePane(for: bar)
        } else {
            currentPane = nil
        }

        // The glass is hosted outside the content layer, so its visibility
        // needs to follow the stationary bar's mask independently.
        if let previous = suppressedGlassPane, previous !== currentPane {
            suppressedGlassPane = nil
            UIView.performWithoutAnimation { previous.isHidden = false }
            record("stationary_glass suppressed=false")
        }
        guard let currentPane, !currentPane.isHidden else { return }
        suppressedGlassPane = currentPane
        UIView.performWithoutAnimation { currentPane.isHidden = true }
        record("stationary_glass suppressed=true frame=\(NSCoder.string(for: currentPane.frame))")
    }

    private func visibleFrame(_ view: UIView, in window: UIWindow) -> CGRect {
        if let layer = view.layer.presentation(), let root = window.layer.presentation() {
            return layer.convert(layer.bounds, to: root)
        }
        return view.convert(view.bounds, to: window)
    }

    private func recordSnapshot(in window: UIWindow) {
        var pending: [UIView] = [window]
        var candidates: [String] = []
        while let view = pending.popLast() {
            let name = NSStringFromClass(type(of: view))
            if view === bar || view === wrapper || name.contains("NowPlayingBar")
                || name.contains("TouchPassthroughView") || name.contains("Snapshot")
                || name.contains("SecondaryBar") || name.contains("Replicant") {
                let rect = visibleFrame(view, in: window)
                if rect.minY.isFinite,
                   view === bar || view === wrapper || (rect.width > 150 && rect.height > 20) {
                    let role = view === bar ? "source" : view === wrapper ? "wrapper" : name
                    let state = MiniPlayerStartupResume.isVisible(view, in: window)
                    let y = String(format: "%.0f", rect.minY)
                    candidates.append("\(role)#\(ObjectIdentifier(view).hashValue):y=\(y),visible=\(state)")
                }
            }
            pending.append(contentsOf: view.subviews)
        }
        let detail = "state=\(gesture?.state.rawValue ?? -1) source_masked=\(hasMaskedBar) views=\(candidates.prefix(12).joined(separator: "|"))"
        guard detail != lastSnapshot else { return }
        lastSnapshot = detail
        record(detail)
    }

    func record(_ message: @autoclosure () -> String) {
        guard UserDefaults.debugLoggingEnabled else { return }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        writeDebugLog("[MiniPlayerStartupPan] +\(elapsed)ms \(message())")
    }
}

private final class MiniPlayerStartupTrace {
    private struct ConnectTap {
        let number: Int
        let time: TimeInterval
        let previousPresentation: ObjectIdentifier?
    }

    private static weak var active: MiniPlayerStartupTrace?
    private weak var bar: UIView?
    private weak var gradient: UIView?
    private var lastBackdrop: String?
    private var lastRoute: String?
    private var lastConnectButton: String?
    private var lastActionBinding: String?
    private var tapNumber = 0
    private var pendingTaps: [ConnectTap] = []
    private let startedAt = ProcessInfo.processInfo.systemUptime

    static func start(on bar: UIView) {
        guard UserDefaults.debugLoggingEnabled else { return }
        let trace = MiniPlayerStartupTrace(bar: bar)
        active = trace
        MiniPlayerLocalRoute.beginTrace()
        writeDebugLog("[MiniPlayerStartupTrace] connect_timeline version=10")
        DispatchQueue.main.async { trace.sample() }
    }

    private init(bar: UIView) { self.bar = bar }

    fileprivate static func observeTouch(_ event: UIEvent, in window: UIWindow) {
        guard event.type == .touches, let trace = active, let bar = trace.bar,
              bar.window === window, UserDefaults.debugLoggingEnabled,
              let button = MiniPlayerStableOutput.nativeOutputButton(in: bar),
              let touch = event.allTouches?.first(where: {
                  $0.phase == .ended && button.bounds.contains($0.location(in: button))
              }) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - trace.startedAt < 22 else { return }

        trace.tapNumber += 1
        let shown = trace.presentedController(in: window)
        let tap = ConnectTap(number: trace.tapNumber, time: now,
                             previousPresentation: shown.map { ObjectIdentifier($0) })
        trace.pendingTaps.append(tap)
        let hit = touch.view
        let hitType = hit.map { NSStringFromClass(type(of: $0)) } ?? "none"
        let hitButton = hit?.isDescendant(of: button) == true
        let stamp = Int((now - trace.startedAt) * 1000)
        writeDebugLog("[MiniPlayerStartupTrace] +\(stamp)ms connect_tap #\(tap.number) hit_button=\(hitButton) hit_type=\(hitType) \(MiniPlayerStableOutput.nativeButtonState(in: bar)) binding=\(trace.actionBinding(in: bar))")
    }

    fileprivate static func actionTap(from sender: Any?) -> Int? {
        guard let trace = active, let tap = trace.pendingTaps.last, UserDefaults.debugLoggingEnabled,
              let bar = trace.bar, let sender = sender as? UIView, sender.isDescendant(of: bar),
              let button = MiniPlayerStableOutput.nativeOutputButton(in: bar),
              sender.isDescendant(of: button) || button.isDescendant(of: sender) else { return nil }
        return tap.number
    }

    fileprivate static func observeAction(tap: Int, action: Selector, receiver: Any?, stage: String) {
        let receiverType = (receiver as? NSObject).map { NSStringFromClass(type(of: $0)) } ?? "responder_chain"
        logConnect("connect_tap #\(tap) action=\(NSStringFromSelector(action)) receiver=\(receiverType) \(stage)")
    }

    fileprivate static func observePresentation(from presenter: UIViewController, to destination: UIViewController) {
        guard let trace = active, let tap = trace.pendingTaps.last,
              let window = trace.bar?.window, presenter.viewIfLoaded?.window === window else { return }
        logConnect("connect_tap #\(tap.number) present_requested presenter=\(NSStringFromClass(type(of: presenter))) destination=\(NSStringFromClass(type(of: destination)))")
    }

    fileprivate static func logConnect(_ event: @autoclosure () -> String) {
        guard let trace = active, UserDefaults.debugLoggingEnabled else { return }
        let stamp = Int((ProcessInfo.processInfo.systemUptime - trace.startedAt) * 1000)
        writeDebugLog("[MiniPlayerStartupTrace] +\(stamp)ms \(event())")
    }

    private func actionBinding(in bar: UIView) -> String {
        guard let view = MiniPlayerStableOutput.nativeOutputButton(in: bar) else { return "no_button" }
        guard let control = (view as? UIControl) ?? view.eeveeFirst(UIControl.self, where: { _ in true }) else {
            return "no_control"
        }
        let bindings = control.allTargets.compactMap { item -> String? in
            guard let receiver = item.base as? NSObject,
                  let actions = control.actions(forTarget: receiver, forControlEvent: .touchUpInside),
                  !actions.isEmpty else { return nil }
            return "\(NSStringFromClass(type(of: receiver))).\(actions.sorted().joined(separator: ","))"
        }
        return bindings.isEmpty ? "no_touch_up_target" : bindings.sorted().joined(separator: "|")
    }

    private var lastGeometry = ""
    private var lastPageOffset: CGFloat?
    private var scrolling = false

    private var lastMarquee = ""
    private weak var marqueeLabel: UILabel?

    private func sampleGeometry(_ bar: UIView) {
        var fields: [String] = []
        var offset: CGFloat?
        var moving = false
        var stack = bar.subviews
        while let view = stack.popLast() {
            guard !view.isHidden, view.alpha > 0.01 else { continue }
            if let scroll = view as? UIScrollView,
               NSStringFromClass(type(of: scroll)).contains("InformationCollectionView") {
                offset = scroll.contentOffset.x
                moving = scroll.isTracking || scroll.isDecelerating || scroll.isDragging
            }
            if let label = view as? UILabel, !label.bounds.isEmpty,
               let role = MiniPlayerStableOutput.labelRole(label) {
                var rect = label.convert(label.bounds, to: bar)
                if let layer = label.layer.presentation(), let parent = bar.layer.presentation(),
                   label.layer.animation(forKey: MiniPlayerLabelEdit.baselineKey) != nil {
                    rect.origin.y = layer.convert(layer.bounds, to: parent).minY
                }
                if rect.intersects(bar.bounds) {
                    if role == "track" && rect.width > bar.bounds.width * 0.55 {
                        let replaced = marqueeLabel !== label
                        marqueeLabel = label
                        let state = "layerAnimations=\(label.layer.animationKeys()?.count ?? 0) parentAnimations=\(label.superview?.layer.animationKeys()?.count ?? 0)"
                        if replaced || lastMarquee != state {
                            lastMarquee = state
                            Self.logConnect("long_title changed=\(replaced) \(state)")
                        }
                    }
                    fields.append(role + String(format: "(x=%.1f y=%.1f w=%.1f h=%.1f font=%.1f)",
                        Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height), Double(label.font.pointSize)))
                }
            }
            stack.append(contentsOf: view.subviews)
        }
        if let offset {
            let delta = offset - (lastPageOffset ?? offset)
            if moving != scrolling || abs(delta) > 0.5 {
                Self.logConnect("native_paging moving=\(moving) dx=\(Int(delta.rounded()))")
            }
            scrolling = moving
            lastPageOffset = offset
        }
        let geometry = fields.sorted().joined(separator: " ")
        if geometry != lastGeometry {
            lastGeometry = geometry
            Self.logConnect("bar_geometry \(geometry)")
        }
    }

    private func sample() {
        guard let bar, UserDefaults.debugLoggingEnabled else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        guard elapsed < 22 || !pendingTaps.isEmpty else { return }
        if let window = bar.window {
            let stamp = Int(elapsed * 1000)
            sampleConnectPresentation(in: window, stamp: stamp)
            sampleGeometry(bar)
            _ = MiniPlayerLocalRoute.current(matching: AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName)
            if gradient?.window !== window, let cls = MiniPlayerNativeBackdrop.gradientClass {
                gradient = window.eeveeFirst(UIView.self) { $0.isKind(of: cls) }
            }
            let backdrop = gradient.map { backdropState($0, in: window) } ?? "missing"
            if backdrop != lastBackdrop {
                lastBackdrop = backdrop
                writeDebugLog("[MiniPlayerStartupTrace] +\(stamp)ms backdrop \(backdrop)")
            }
            let route = routeState(in: bar)
            if route != lastRoute {
                lastRoute = route
                writeDebugLog("[MiniPlayerStartupTrace] +\(stamp)ms route \(route)")
            }
            let connectButton = MiniPlayerStableOutput.nativeButtonState(in: bar)
            if connectButton != lastConnectButton {
                lastConnectButton = connectButton
                writeDebugLog("[MiniPlayerStartupTrace] +\(stamp)ms connect_button \(connectButton)")
            }
            let binding = actionBinding(in: bar)
            if binding != lastActionBinding {
                lastActionBinding = binding
                writeDebugLog("[MiniPlayerStartupTrace] +\(stamp)ms connect_action_binding \(binding)")
            }
        } else if elapsed >= 22 {
            pendingTaps.removeAll()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { self.sample() }
    }

    private func sampleConnectPresentation(in window: UIWindow, stamp: Int) {
        guard let latest = pendingTaps.last else { return }
        if let shown = presentedController(in: window), ObjectIdentifier(shown) != latest.previousPresentation {
            writeDebugLog("[MiniPlayerStartupTrace] +\(stamp)ms connect_tap #\(latest.number) presented=\(NSStringFromClass(type(of: shown)))")
            pendingTaps.removeLast()
        }
        let now = ProcessInfo.processInfo.systemUptime
        pendingTaps.removeAll { tap in
            guard now - tap.time >= 2 else { return false }
            writeDebugLog("[MiniPlayerStartupTrace] +\(stamp)ms connect_tap #\(tap.number) no_presentation_attributed_within_2s")
            return true
        }
    }

    private func presentedController(in window: UIWindow) -> UIViewController? {
        func find(in controller: UIViewController) -> UIViewController? {
            if let presented = controller.presentedViewController { return presented }
            for child in controller.children.reversed() where child.viewIfLoaded?.window === window {
                if let presented = find(in: child) { return presented }
            }
            return nil
        }
        return window.rootViewController.flatMap { find(in: $0) }
    }

    private func backdropState(_ view: UIView, in window: UIWindow) -> String {
        let rect = view.convert(view.bounds, to: window)
        let live = view.layer.presentation()
        let liveRect: CGRect
        if let live, let root = window.layer.presentation() {
            liveRect = live.convert(live.bounds, to: root)
        } else {
            liveRect = rect
        }
        let height = view.constraints.first {
            $0.isActive && $0.firstItem === view && $0.firstAttribute == .height && $0.secondItem == nil
        }?.constant ?? -1
        let layers = [view.layer] + (view.layer.sublayers ?? []).flatMap { layer in
            [layer] + (layer.sublayers ?? [])
        }
        let stops = layers.compactMap { layer -> String? in
            guard let shade = (layer.presentation() ?? layer) as? CAGradientLayer else { return nil }
            let locations = (shade.locations ?? []).map { String(format: "%.2f", $0.doubleValue) }.joined(separator: ",")
            let colors = (shade.colors as? [CGColor] ?? []).map { color -> String in
                let components = color.components ?? []
                return components.map { String(format: "%.2f", $0) }.joined(separator: "/")
            }.joined(separator: ",")
            return "locations=\(locations) rgba=\(colors) height=\(Int(shade.bounds.height.rounded()))"
        }.joined(separator: " | ")
        return String(format: "y=%.1f height=%.1f target=%.1f liveY=%.1f liveHeight=%.1f alpha=%.2f liveAlpha=%.2f hidden=%d ",
                      rect.minY, rect.height, height, liveRect.minY, liveRect.height,
                      view.alpha, Double(live?.opacity ?? view.layer.opacity), view.isHidden ? 1 : 0) + stops
    }

    private func routeState(in bar: UIView) -> String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let local = outputs.map { $0.portType.rawValue }.joined(separator: ",")
        let names = outputs.map(\.portName).filter { !$0.isEmpty }
        var visible = true
        var ancestor: UIView? = bar
        while let view = ancestor {
            if view.isHidden || view.alpha < 0.01 { visible = false; break }
            ancestor = view.superview
        }
        let matchingLabel = visible && bar.eeveeFirst(UIView.self) { view in
            guard !view.isHidden, view.alpha > 0.01, !view.bounds.isEmpty,
                  !MiniPlayerStableOutput.isTemporary(view) else { return false }
            let values = [(view as? UILabel)?.text, view.accessibilityLabel, view.accessibilityValue].compactMap { $0 }
            return values.contains { value in names.contains { value.localizedCaseInsensitiveContains($0) } }
        } != nil
        return "local=\(local) barVisible=\(visible) nativeOutputNameInBar=\(matchingLabel)"
    }
}

private final class MiniPlayerNativeBackdrop {
    private static let containerClass = NSClassFromString("_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl")
    static let gradientClass = NSClassFromString("_TtC23NavigationUI_TabBarImpl18TabBarGradientView")
    private static let providerSelector = Selector(("spt_contentBottomLayoutGuideProvider"))
    private static let insetSelector = Selector(("scrollIndicatorBottomLayoutGuide"))
    private static var hookedProviderClass: ObjectIdentifier?
    private static weak var layoutProvider: NSObject?
    private static var startupInset: Double = 0
    private static var readStartupInset = false

    private weak var container: UIViewController?
    private weak var gradient: UIView?
    private weak var heightConstraint: NSLayoutConstraint?
    private var previousInset: Double?
    private var preparedHeight: CGFloat?

    init?(tabs: UIView) {
        guard let containerClass = Self.containerClass, let gradientClass = Self.gradientClass else { return nil }
        var responder: UIResponder? = tabs
        while let current = responder {
            if let owner = current as? UIViewController, owner.isKind(of: containerClass),
               let root = owner.viewIfLoaded,
               let gradient = root.eeveeFirst(UIView.self, where: { $0.isKind(of: gradientClass) }),
               let height = gradient.constraints.first(where: {
                   $0.isActive && $0.firstItem === gradient && $0.firstAttribute == .height
                       && $0.secondItem == nil && $0.relation == .equal
               }) {
                container = owner
                self.gradient = gradient
                heightConstraint = height
                return
            }
            responder = current.next
        }
        return nil
    }

    func prepare(barHeight: CGFloat) -> Bool {
        guard let container, let gradient, let heightConstraint, gradient.window != nil,
              !gradient.isHidden, gradient.alpha > 0, heightConstraint.isActive, barHeight > 0,
              Self.layoutProvider == nil else { return false }

        // Spotify 9.2.0's settled compact layout reserves 16 points beyond the bar's bounds.
        let inset = Double(barHeight + 16)
        if previousInset == inset, preparedHeight == heightConstraint.constant { return true }
        guard container.responds(to: Self.providerSelector),
              let provider = container.perform(Self.providerSelector)?.takeUnretainedValue() as? NSObject,
              Self.hookInset(on: provider) else { return false }

        // Let Spotify compute and apply the gradient's own constraint. Only this synchronous
        // update sees the startup inset. Normal layout and scroll indicators keep their value.
        Self.layoutProvider = provider
        Self.startupInset = inset
        Self.readStartupInset = false
        container.viewSafeAreaInsetsDidChange()
        Self.layoutProvider = nil
        guard Self.readStartupInset, heightConstraint.constant > 0 else { return false }

        if preparedHeight == nil {
            writeDebugLog("[MiniPlayerStartup] native_backdrop_prepared height=\(heightConstraint.constant)")
        }
        previousInset = inset
        preparedHeight = heightConstraint.constant
        container.viewIfLoaded?.layoutIfNeeded()
        return true
    }

    func restore() {
        guard preparedHeight != nil, let container else { return }
        container.viewSafeAreaInsetsDidChange()
    }

    private static func hookInset(on provider: NSObject) -> Bool {
        let cls: AnyClass = type(of: provider)
        let identity = ObjectIdentifier(cls)
        if let hookedProviderClass { return hookedProviderClass == identity }
        let selector = insetSelector
        guard let method = class_getInstanceMethod(cls, selector),
              method_getNumberOfArguments(method) == 2,
              let encoding = method_getTypeEncoding(method), String(cString: encoding).first == "d" else { return false }
        typealias Getter = @convention(c) (NSObject, Selector) -> Double
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let replacement = imp_implementationWithBlock({ (target: NSObject) -> Double in
            let native = original(target, selector)
            guard Thread.isMainThread, target === layoutProvider else { return native }
            readStartupInset = true
            return max(native, startupInset)
        } as @convention(block) (NSObject) -> Double)
        if !class_addMethod(cls, selector, replacement, encoding) {
            class_replaceMethod(cls, selector, replacement, encoding)
        }
        hookedProviderClass = identity
        return true
    }
}

private final class MiniPlayerStartupTicker: NSObject {
    @objc func tick() { MiniPlayerStartupResume.sampleBar() }
}

// Only read the aggregator that Spotify has already given its bar. Never create
// a Connect entity, change playback, or send the local route to remote devices.
private enum MiniPlayerLocalRoute {
    private static weak var manager: AnyObject?
    private static weak var integration: NSObject?
    private static var lastStatus = ""
    private static var firstOutput: TimeInterval?
    private static var refreshed = false
    private static weak var deliveredTo: NSObject?
    private static weak var deliveredBy: AnyObject?
    static func receivedLocal(_ source: AnyObject, observer: NSObject, hasDevice: Bool) {
        deliveredBy = hasDevice ? source : nil
        deliveredTo = hasDevice ? observer : nil
        MiniPlayerStartupTrace.logConnect("local_event available=\(hasDevice) sinceActivationMs=\(Int((ProcessInfo.processInfo.systemUptime - start) * 1000))")
    }
    static let start = ProcessInfo.processInfo.systemUptime

    // The manager is a Swift root class, not an NSObject subclass. Inspect
    // its Objective-C entry point only on the build verified by activate().
    private static var installed = false
    static func install() {
        _ = start
        let selector = NSSelectorFromString("addObserver:")
        guard !installed,
              let cls = NSClassFromString("_TtC22Connect_AggregatorImpl24ConnectAggregatorManager"),
              let method = class_getInstanceMethod(cls, selector),
              let encoding = method_getTypeEncoding(method), String(cString: encoding) == "v24@0:8@16" else { return }
        typealias Register = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Register.self)
        let replacement = imp_implementationWithBlock({ (source: AnyObject, observer: AnyObject) in
            original(source, selector, observer)
            if let receiver = observer as? NSObject { registered(source, observer: receiver) }
        } as @convention(block) (AnyObject, AnyObject) -> Void)
        class_replaceMethod(cls, selector, replacement, encoding)
        installed = true
    }

    private static var inspected = Set<String>()
    private static var sources = Set<String>()
    static func beginTrace() {
        lastStatus = ""
        inspected.removeAll()
        sources.removeAll()
    }

    // Only class names, relevant selector signatures and code locations.
    // Never record a device identifier, port name or the contents of a model.
    static func describe(_ role: String, _ object: AnyObject?) {
        guard UserDefaults.debugLoggingEnabled, !inspected.contains(role),
              let object, let cls = object_getClass(object) else { return }
        inspected.insert(role)
        var count: UInt32 = 0
        var signatures: [String] = []
        let terms = ["output", "device", "local", "route", "entity", "connect", "state",
                     "render", "caption", "update", "start", "activate", "config", "title"]
        if let methods = class_copyMethodList(cls, &count) {
            defer { free(methods) }
            for i in 0..<Int(count) {
                let method = methods[i]
                let name = NSStringFromSelector(method_getName(method))
                let lower = name.lowercased()
                if terms.contains(where: { lower.contains($0) }), let enc = method_getTypeEncoding(method) {
                    signatures.append(name + "=" + String(cString: enc))
                }
            }
        }
        MiniPlayerStartupTrace.logConnect("native_api role=\(role) type=\(String(cString: class_getName(cls))) methods=\(signatures.sorted().prefix(36).joined(separator: ","))")
    }

    static func origin(_ kind: String) {
        guard Thread.isMainThread, UserDefaults.debugLoggingEnabled,
              sources.insert(kind).inserted else { return }
        let frames = Thread.callStackSymbols.dropFirst(2).prefix(10).map { frame in
            frame.split(separator: " ").dropFirst(3).joined(separator: " ")
        }
        MiniPlayerStartupTrace.logConnect("native_origin kind=\(kind) sinceStartMs=\(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) stack=\(frames.joined(separator: "|"))")
    }

    static func supplied(_ source: AnyObject) {
        DispatchQueue.main.async { [weak source] in
            guard let source, manager == nil else { return }
            manager = source
            MiniPlayerStartupTrace.logConnect("route_service_supplied")
            if UserDefaults.debugLoggingEnabled { _ = current(matching: nil) }
            MiniPlayerStableOutput.routeAvailable()
        }
    }

    static func registered(_ source: AnyObject, observer: NSObject) {
        guard let cls = NSClassFromString(MiniPlayerStartupConnectIntegrationHook.targetName),
              observer.isKind(of: cls) else { return }
        // Registration may happen under a lock. Read state only after it returns.
        DispatchQueue.main.async { [weak source, weak observer] in
            guard let source, let observer else { return }
            guard manager !== source || integration !== observer else { return }
            refreshed = false
            lastStatus = ""
            if manager !== source { firstOutput = nil }
            manager = source
            integration = observer
            MiniPlayerStartupTrace.logConnect("bar_observer_registered")
            if UserDefaults.debugLoggingEnabled { _ = current(matching: nil) }
            MiniPlayerStableOutput.routeAvailable()
        }
    }

    private static func get(_ source: AnyObject?, _ key: String) -> AnyObject? {
        let selector = NSSelectorFromString(key)
        guard let source, let cls = object_getClass(source), let m = class_getInstanceMethod(cls, selector),
              let encoding = method_getTypeEncoding(m), String(cString: encoding) == "@16@0:8" else { return nil }
        typealias Read = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        let read = unsafeBitCast(method_getImplementation(m), to: Read.self)
        return read(source, selector)?.takeUnretainedValue()
    }

    static func flag(_ source: AnyObject?, _ key: String) -> Bool? {
        let selector = NSSelectorFromString(key)
        guard let source, let cls = object_getClass(source), let m = class_getInstanceMethod(cls, selector),
              let encoding = method_getTypeEncoding(m), String(cString: encoding) == "B16@0:8" else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(m), to: Getter.self)(source, selector)
    }

    struct Snapshot {
        let remote: Bool
        let name: String?
    }

    static func current(matching port: String?, refresh: Bool = false) -> Snapshot {
        let local = get(manager, "localEntity")
        let output = get(local, "localAudioOutput")
        let name = get(output, "name") as? String
        let active = get(manager, "activeConnectEntity")
        let remote = flag(active, "isSelf") == false || flag(manager, "isPlayingRemotely") == true
        let matches = port.map { name?.caseInsensitiveCompare($0) == .orderedSame } == true
        if name?.isEmpty == false, firstOutput == nil { firstOutput = ProcessInfo.processInfo.systemUptime }
        if UserDefaults.debugLoggingEnabled {
            describe("manager", manager)
            describe("integration", integration)
            describe("local", local)
            describe("output", output)
            describe("active", active)
            let first = firstOutput.map { Int(($0 - start) * 1000) } ?? -1
            let status = "observer=\(integration != nil) active=\(active != nil) manager=\(manager != nil) local=\(local != nil) output=\(output != nil) firstNameSinceActivationMs=\(first) matches=\(matches) remote=\(remote)"
            if status != lastStatus {
                lastStatus = status
                MiniPlayerStartupTrace.logConnect("local_route \(status)")
            }
        }
        // One refresh of the bar UI only, with Spotify's real local endpoint.
        // The manager, playback destination and device list are never modified.
        if refresh, !refreshed, matches, !remote, let manager, let integration, let local,
           flag(local, "isSelf") == true {
            // Do not redeliver the same callback and restart a scrolling title.
            if deliveredBy === manager && deliveredTo === integration {
                refreshed = true
                MiniPlayerStartupTrace.logConnect("bar_local_refresh_skipped already_delivered")
                return Snapshot(remote: remote, name: name)
            }
            let selector = NSSelectorFromString("aggregator:didUpdateLocalDevice:")
            if let method = class_getInstanceMethod(type(of: integration), selector),
               let encoding = method_getTypeEncoding(method), String(cString: encoding) == "v32@0:8@16@24" {
                refreshed = true
                typealias Notify = @convention(c) (NSObject, Selector, AnyObject, AnyObject) -> Void
                let notify = unsafeBitCast(method_getImplementation(method), to: Notify.self)
                MiniPlayerStartupTrace.logConnect("bar_local_refresh")
                notify(integration, selector, manager, local)
            }
        }
        return Snapshot(remote: remote, name: matches && !remote ? name : nil)
    }
}

// A temporary edit belongs to one native label, not one track. Spotify can
// recycle a cell or replace its content while a swipe is still in progress.
private final class MiniPlayerLabelEdit {
    private static let key = NSAttributedString.Key("EeveeStartupText")
    weak var label: UILabel?
    weak var second: UILabel?
    private let original: NSAttributedString?
    private let secondText: String?
    private let oldMask: CALayer?
    private let mask = CALayer()
    fileprivate static let baselineKey = "EeveeStartupTitleBaseline"
    private let token = UUID().uuidString
    private let value: String

    init(_ label: UILabel, text: NSAttributedString, second: UILabel? = nil) {
        self.label = label
        self.second = second
        original = label.attributedText ?? label.text.map { NSAttributedString(string: $0) }
        secondText = second?.text
        oldMask = second?.layer.mask
        value = text.string
        let copy = NSMutableAttributedString(attributedString: text)
        copy.addAttribute(Self.key, value: token, range: NSRange(location: 0, length: copy.length))
        label.attributedText = copy
        if ownsText { second?.layer.mask = mask }
    }

    // Spotify can replace the complete position animation when it starts a
    // marquee. Keep our baseline on a separate channel from that animation.
    private var needsBaseline = false
    private var lastBaseline = ""
    func align(in bar: UIView, verifiedPair: Bool = false) {
        guard let label, let second, label.isDescendant(of: bar),
              second.isDescendant(of: bar) else { return }
        let top = label.convert(label.bounds, to: bar)
        let bottom = second.convert(second.bounds, to: bar)
        let spacing = bottom.minY - top.minY
        let layer = label.layer
        let existing = layer.animation(forKey: Self.baselineKey) as? CABasicAnimation
        // Only a verified local pair may retain its offset through empty
        // geometry. Do not shift an already aligned native row.
        if verifiedPair && (top.isEmpty || bottom.isEmpty) { needsBaseline = true }
        if !top.isEmpty && !bottom.isEmpty && spacing > 7 {
            needsBaseline = abs(spacing - 18) < 0.5 && abs(top.height - 18) < 0.5
        }
        if abs(top.minY - 12) < 0.5 && !top.isEmpty { needsBaseline = false }
        guard needsBaseline else {
            if existing != nil { layer.removeAnimation(forKey: Self.baselineKey) }
            return
        }
        guard existing == nil else { return }
        let fullTransform = (layer.animationKeys() ?? []).contains { key in
            guard key != Self.baselineKey else { return false }
            return (layer.animation(forKey: key) as? CAPropertyAnimation)?.keyPath == "transform"
        }
        let channel = fullTransform ? "position.y" : "transform.translation.y"
        if UserDefaults.debugLoggingEnabled && lastBaseline != channel {
            lastBaseline = channel
            MiniPlayerStartupTrace.logConnect("baseline channel=\(channel) modelY=\(top.minY) spacing=\(spacing) width=\(top.width)")
        }
        let offset = CABasicAnimation(keyPath: channel)
        offset.isAdditive = true
        offset.fromValue = NSNumber(value: 2)
        offset.toValue = NSNumber(value: 2)
        offset.duration = 60
        label.layer.add(offset, forKey: Self.baselineKey)
    }

    func keep(in bar: UIView) -> Bool {
        guard let second, second.isDescendant(of: bar), secondText == second.text,
              ownsText else { return false }
        if second.layer.mask == nil || second.layer.mask === oldMask {
            second.layer.mask = mask
        }
        guard second.layer.mask === mask else { return false }
        align(in: bar)
        return true
    }

    var ownsText: Bool {
        guard let text = label?.attributedText, text.length > 0, text.string == value else { return false }
        return (text.attribute(Self.key, at: 0, effectiveRange: nil) as? String) == token
    }

    var valid: Bool {
        ownsText && secondText == second?.text && (secondText == nil || second?.layer.mask === mask)
    }

    func restore() {
        if secondText != nil { label?.layer.removeAnimation(forKey: Self.baselineKey) }
        if ownsText { label?.attributedText = original }
        if second?.layer.mask === mask { second?.layer.mask = oldMask }
    }
}

private final class MiniPlayerIconEdit {
    weak var view: UIImageView?
    private let previous: UIImage?
    private let previousTint: UIColor?
    private let applied: UIImage
    private let color: UIColor

    init(_ view: UIImageView, image: UIImage, color: UIColor) {
        self.view = view
        previous = view.image
        previousTint = view.tintColor
        applied = image
        self.color = color
        view.tintColor = color
        view.image = image
    }

    var valid: Bool { view?.image === applied && view?.tintColor == color }

    func restore() {
        guard let view else { return }
        guard view.image === applied else { return }
        view.image = previous
        if view.tintColor == color { view.tintColor = previousTint }
    }
}

private final class MiniPlayerStableOutput: NSObject {
    private struct Port: Equatable {
        let name: String
        let icon: String
        let captionIcon: String

        static func current() -> Port? {
            for output in AVAudioSession.sharedInstance().currentRoute.outputs {
                guard !output.portName.isEmpty else { continue }
                let glyphs: (String, String)
                switch output.portType {
                case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: glyphs = ("\u{F336}", "\u{F494}")
                case .airPlay: glyphs = ("\u{F553}", "\u{F552}")
                case .carAudio: glyphs = ("\u{F3D8}", "\u{F271}")
                case .headphones: glyphs = ("\u{F336}", "\u{F335}")
                default: continue
                }
                return Port(name: output.portName, icon: glyphs.0, captionIcon: glyphs.1)
            }
            return nil
        }
    }

    private struct Track: Equatable {
        let title: String
        let artist: String

        init?(state: NSObject) {
            guard let item = MiniPlayerStableOutput.object(state, "track") as? NSObject,
                  let title = MiniPlayerStableOutput.object(item, "trackTitle") as? String,
                  !title.isEmpty else { return nil }
            self.title = title
            artist = MiniPlayerStableOutput.object(item, "spt_artistsString") as? String
                ?? MiniPlayerStableOutput.object(item, "artistName") as? String ?? ""
        }
    }

    private final class MaskedView {
        weak var view: UIView?
        let previousMask: CALayer?
        let mask = CALayer()

        init(_ view: UIView) {
            self.view = view
            previousMask = view.layer.mask
        }
    }

    private static let informationClass = NSClassFromString("_TtC18NowPlaying_BarImpl25InformationViewController")
    private static let connectInformationClass = NSClassFromString("_TtC18NowPlaying_BarImpl32ConnectInformationViewController")
    private static let connectButtonClasses = [
        MiniPlayerStartupConnectButtonViewHook.targetName,
        MiniPlayerStartupConnectSwitcherViewHook.targetName
    ].compactMap(NSClassFromString)
    private static let connectStateClass = NSClassFromString(MiniPlayerStartupConnectStateViewHook.targetName)
    private static let stockGreen = UIColor(red: 30.0 / 255, green: 215.0 / 255, blue: 96.0 / 255, alpha: 1)
    private static let controlSpacing: CGFloat = 44
    private static let iconSize: CGFloat = 24
    private static let saveButtonFlag = "ios-feature-nowplayingbar.add_button"
    private static let hideConnectButton = UserDefaults.nowPlayingBarOptions.hideConnect
    private static var track: Track?
    private static var presentation: MiniPlayerStableOutput?
    private static var remotePlayback = false
    private static weak var attachedVideoController: UIViewController?
    private static var lastConnectEntityState: String?

    private weak var bar: UIView?
    private let overlay = UIView()
    private let outputName = UILabel()
    private let outputIcon = UIImageView()
    private let captionIcon = UIImageView()
    private let caption = UIStackView()
    private let iconFont: UIFont?
    private var renderedPort: Port?
    private var maskedViews: [MaskedView] = []
    private var routeObserver: NSObjectProtocol?
    private var pendingRouteCheck: DispatchWorkItem?
    private var pendingProbe: DispatchWorkItem?
    private var remainingProbes = 0
    private var nativeCaption = false
    private var nativeRows = false
    private var previousReady = false
    private var checkedIconAfterCaption = false
    private var lastProbeState: String?
    private var updating = false
    // Cache just the last few verified pairs for the short gap between
    // preview and commit. Never infer the incoming artist from the old page.
    private struct RowPair: Equatable {
        let title: String
        let artist: String
    }
    private var rowPairs: [RowPair] = []
    private var lastFrameState = ""
    private var lastGateState = ""
    private var lastParts = ""
    private var didLogPager = false
    private var pendingCells: [UIView] = []
    private var cellEdits: [MiniPlayerLabelEdit] = []
    private var stopUpdates: (() -> Void)?
    private var marquee = StartupMarquee()
    private var captionSamples = 0
    private var lastCaptionPoint = CGPoint.zero
    private var rowObserver: CFRunLoopObserver?
    private weak var carousel: UICollectionView?
    private var lastPlayback: Bool?
    private var rowDeadline: TimeInterval = 0
    private var captionEdit: MiniPlayerLabelEdit?
    private var buttonGlyph: MiniPlayerLabelEdit?
    private var buttonEdit: MiniPlayerIconEdit?
    private static let infoCells = [
        MiniPlayerStartupCellHook.targetName, MiniPlayerStartupCellV2Hook.targetName
    ].compactMap(NSClassFromString)

    private static func isInfoCell(_ cell: UIView) -> Bool {
        infoCells.contains { cell.isKind(of: $0) }
    }

    static func labelRole(_ label: UILabel) -> String? {
        if label === presentation?.outputName { return "fallbackDevice" }
        if label === presentation?.captionEdit?.label, presentation?.captionEdit?.ownsText == true { return "earlyDevice" }
        var ancestor: UIView? = label
        while let item = ancestor {
            if isInfoCell(item) {
                if presentation?.cellEdits.contains(where: { $0.second === label }) == true { return nil }
                if let track, label.text == track.artist { return "artist" }
                return "track"
            }
            if classIs(item, connectStateClass) { return "device" }
            if let owner = item.next as? UIViewController {
                if classIs(owner, informationClass) { return "info" }
                if classIs(owner, connectInformationClass) { return "connect" }
            }
            ancestor = item.superview
        }
        return nil
    }

    static func isTemporary(_ view: UIView) -> Bool {
        guard let presentation else { return false }
        return view.isDescendant(of: presentation.overlay)
            || (view === presentation.captionEdit?.label && presentation.captionEdit?.ownsText == true)
    }

    static func observe(_ state: NSObject?, duringLaunch: Bool) {
        guard duringLaunch || presentation != nil, let state else { return }
        if let renderer = presentation, !renderer.nativeRows {
            if UserDefaults.debugLoggingEnabled, let paused = MiniPlayerLocalRoute.flag(state, "paused"),
               renderer.lastPlayback != paused {
                renderer.lastPlayback = paused
                MiniPlayerStartupTrace.logConnect("playback paused=\(paused)")
            }
            renderer.checkRows()
        }
        guard let newTrack = Track(state: state), track != newTrack else { return }
        track = newTrack
        presentation?.marquee = StartupMarquee()
        MiniPlayerStartupTrace.logConnect("track_changed nativeCarousel=true")
        // A page reload can follow the state notification in the same turn.
        if let renderer = presentation, !renderer.nativeRows {
            DispatchQueue.main.async { [weak renderer] in renderer?.checkRows() }
        }
        presentation?.scheduleProbe(remaining: 6)
    }

    private static func contentHost(in bar: UIView) -> UIView {
        if #available(iOS 26.0, *), let card = GlassNowPlayingBar.contentCard(in: bar) {
            return card
        }
        return bar
    }

    static func prepare(in bar: UIView, play: UIView?) {
        guard presentation == nil, !remotePlayback, !hasAttachedVideo(in: bar),
              let track, let port = Port.current() else { return }
        // Measure and place in the same coordinate space. Native lift and drag
        // animations then move the labels and the controls in a single transaction.
        let host = contentHost(in: bar)
        let bounds = host.bounds
        guard bounds.width >= 200, (35...100).contains(bounds.height) else { return }

        let playRect = controlFrame(play, in: host)
        let playRight = playRect.map { bounds.maxX - $0.midX } ?? 32
        let saveSetting = (RemoteFlags.shared.forced[saveButtonFlag]
            ?? RemoteFlags.launchOverrides[saveButtonFlag]) as? NSNumber
        let includesSaveSlot = saveSetting?.boolValue != false
        let estimatedRight = playRight + controlSpacing * (includesSaveSlot ? 2 : 1)
        let nativeRect = controlFrame(nativeOutputButton(in: bar), in: host)
        let nativeSlot = nativeRect.flatMap { rect -> CGRect? in
            let right = bounds.maxX - rect.midX
            return abs(right - estimatedRight) <= iconSize / 2 ? rect : nil
        }
        // Set the slot before revealing the bar and keep it when Connect finishes laying out.
        let iconRight = nativeSlot.map { bounds.maxX - $0.midX } ?? estimatedRight
        let centerY = (nativeSlot ?? playRect).map { $0.midY - bounds.midY } ?? 0
        let titleLabel = bar.eeveeFirst(UILabel.self) { label in
            let rect = label.convert(label.bounds, to: host)
            return (label.text == track.title || label.text?.hasPrefix(track.title + " • ") == true || label.text?.hasPrefix(track.title + " · ") == true)
                && !rect.isEmpty && bounds.intersects(rect)
                && rect.minX >= bounds.minX + 35 && rect.minX <= bounds.minX + 100
        }
        // A scrolling title is not a stable inset. Prefer the native viewport.
        let viewport = bar.eeveeFirst(UICollectionView.self) {
            NSStringFromClass(type(of: $0)).contains("InformationCollectionView") && !$0.bounds.isEmpty
        }
        let edge = viewport.map { $0.convert($0.bounds, to: host).minX - bounds.minX }
        let measured = titleLabel.map { $0.convert($0.bounds, to: host).minX - bounds.minX }
        let expected = bar.convert(CGPoint(x: bar.bounds.minX + 56, y: bar.bounds.midY), to: host).x - bounds.minX
        let left = [edge, measured].compactMap { $0 }.first(where: { abs($0 - expected) < 1 }) ?? expected
        guard bounds.width - iconRight - left >= 50 else { return }

        let renderer = MiniPlayerStableOutput(
            bar: bar, host: host, titleLabel: titleLabel, textLeft: left,
            iconRight: iconRight, iconCenterY: centerY
        )
        presentation = renderer
        renderer.renderPort(port)
        let anchor = nativeSlot != nil ? "connect" : playRect != nil ? "play" : "bar"
        writeDebugLog("[MiniPlayerStartup] stable_output_installed anchor=\(anchor) save_slot=\(includesSaveSlot) right=\(Int(iconRight.rounded()))")
    }

    static func barDidAppear(_ bar: UIView) {
        guard presentation?.bar === bar else { return }
        presentation?.scheduleProbe(remaining: 8)
    }

    static func barDidLayOut(_ bar: UIView) {
        guard presentation?.bar === bar else { return }
        presentation?.refreshPresentation()
    }

    static func contentDidLayOut(_ controller: UIViewController) {
        guard let bar = presentation?.bar, let view = controller.viewIfLoaded,
              view.isDescendant(of: bar) else { return }
        presentation?.refreshPresentation()
    }

    static func nativeVideoDidAttach(_ controller: UIViewController) {
        attachedVideoController = controller
        presentation?.refreshPresentation()
    }

    static func nativeVideoDidDetach(_ controller: UIViewController) {
        if attachedVideoController === controller { attachedVideoController = nil }
    }

    private static func hasAttachedVideo(in bar: UIView) -> Bool {
        attachedVideoController?.viewIfLoaded?.isDescendant(of: bar) == true
    }

    static func nativeControlDidMove(_ view: UIView) {
        if view.window != nil {
            MiniPlayerStartupTrace.logConnect("connect_view_attached class=\(NSStringFromClass(type(of: view)))")
        }
        guard let presentation, presentation.renderedPort != nil, let bar = presentation.bar,
              view.isDescendant(of: bar), isNativeControl(view) else { return }
        presentation.refreshPresentation()
        presentation.scheduleProbe(remaining: 5)
    }

    static func activeEntityDidChange(_ entity: AnyObject?) {
        let isLocal = MiniPlayerLocalRoute.flag(entity, "isSelf")
        let entityState = isLocal.map { $0 ? "local" : "remote" } ?? "unavailable"
        if UserDefaults.debugLoggingEnabled, entityState != lastConnectEntityState {
            lastConnectEntityState = entityState
            writeDebugLog("[MiniPlayerStartupTrace] connect_entity state=\(entityState)")
        }
        remotePlayback = isLocal == false
        if remotePlayback {
            stop()
        } else if isLocal == true {
            presentation?.scheduleProbe(remaining: 10)
        }
    }

    private static func stop() {
        let previous = presentation
        presentation = nil
        previous?.restoreNativeViews()
    }

    private init(bar: UIView, host: UIView, titleLabel: UILabel?,
                 textLeft: CGFloat, iconRight: CGFloat, iconCenterY: CGFloat) {
        self.bar = bar
        iconFont = Self.iconFont(size: 24)
        super.init()
        let textFont = titleLabel?.font ?? UIFont(name: "SpotifyMixUI-Regular", size: 14) ?? .systemFont(ofSize: 14)
        outputName.font = UIFont(name: textFont.fontName, size: 11) ?? .systemFont(ofSize: 11)
        outputName.textColor = Self.stockGreen
        outputName.lineBreakMode = .byTruncatingTail
        for icon in [captionIcon, outputIcon] {
            icon.tintColor = Self.stockGreen
            icon.contentMode = .center
        }

        caption.addArrangedSubview(captionIcon)
        caption.addArrangedSubview(outputName)
        caption.axis = .horizontal
        caption.alignment = .center
        caption.spacing = 4
        captionIcon.translatesAutoresizingMaskIntoConstraints = false
        overlay.frame = host.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.isUserInteractionEnabled = false
        overlay.accessibilityElementsHidden = true
        caption.translatesAutoresizingMaskIntoConstraints = false
        outputIcon.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(caption)
        overlay.addSubview(outputIcon)
        NSLayoutConstraint.activate([
            captionIcon.widthAnchor.constraint(equalToConstant: 12),
            captionIcon.heightAnchor.constraint(equalToConstant: 12),
            outputIcon.widthAnchor.constraint(equalToConstant: Self.iconSize),
            outputIcon.heightAnchor.constraint(equalToConstant: Self.iconSize),
            caption.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: textLeft),
            caption.centerYAnchor.constraint(equalTo: outputIcon.centerYAnchor, constant: ceil(textFont.lineHeight / 2)),
            caption.trailingAnchor.constraint(equalTo: outputIcon.leadingAnchor, constant: -12),
            outputIcon.centerXAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -iconRight),
            outputIcon.centerYAnchor.constraint(equalTo: overlay.centerYAnchor, constant: iconCenterY)
        ])
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.routeDidChange() }
    }

    deinit {
        pendingRouteCheck?.cancel()
        stopUpdates?()
        if let rowObserver { CFRunLoopObserverInvalidate(rowObserver) }
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
    }

    private func routeDidChange() {
        pendingRouteCheck?.cancel()
        pendingRouteCheck = nil
        if let port = Port.current() {
            renderPort(port)
            return
        }
        // An audio-session reconfiguration can temporarily report the phone speaker.
        let check = DispatchWorkItem { [weak self] in
            guard let self, Self.presentation === self else { return }
            self.pendingRouteCheck = nil
            self.renderPort(Port.current())
        }
        pendingRouteCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: check)
    }

    private func renderPort(_ port: Port?) {
        guard Self.presentation === self, renderedPort != port else { return }
        guard let port else {
            Self.stop()
            MiniPlayerStartupTrace.logConnect("local_handoff nativeCarousel=true")
            return
        }
        pendingProbe?.cancel()
        pendingProbe = nil
        remainingProbes = 0
        lastGateState = ""
        lastFrameState = ""
        rowPairs.removeAll()
        previousReady = false
        captionSamples = 0
        nativeCaption = false
        nativeRows = false
        checkedIconAfterCaption = false
        lastProbeState = nil
        restoreDevice()
        renderedPort = port
        let snapshot = MiniPlayerLocalRoute.current(matching: port.name)
        guard !snapshot.remote else { Self.stop(); return }
        outputName.text = snapshot.name ?? port.name
        let symbol: String
        switch port.icon {
        case "\u{F553}": symbol = "airplay.audio"
        case "\u{F3D8}": symbol = "car"
        default: symbol = "headphones"
        }
        outputIcon.image = image(port.icon, size: Self.iconSize, fallback: symbol)
        captionIcon.image = image(port.captionIcon, size: 12, fallback: symbol)
        overlay.layoutIfNeeded()
        refreshPresentation()
        watchRows()
        scheduleProbe(remaining: 44)
    }

    private func image(_ glyph: String, size: CGFloat, fallback: String) -> UIImage? {
        guard let iconFont else {
            return UIImage(systemName: fallback, withConfiguration: UIImage.SymbolConfiguration(pointSize: size))
        }
        let canvas = CGSize(width: size, height: size)
        let attributes: [NSAttributedString.Key: Any] = [.font: iconFont.withSize(size)]
        let string = glyph as NSString
        let dimensions = string.size(withAttributes: attributes)
        return UIGraphicsImageRenderer(size: canvas).image { _ in
            string.draw(at: CGPoint(x: (size - dimensions.width) / 2, y: (size - dimensions.height) / 2),
                        withAttributes: attributes)
        }.withRenderingMode(.alwaysTemplate)
    }

    // Reuse only the timing of a matching horizontal title animation. Let
    // Spotify supply the path, clipping, speed and repeat behavior.
    private final class StartupMarquee {
        private weak var previous: UILabel?
        private var title = ""
        private var width: CGFloat = 0
        private var start: CFTimeInterval = 0
        private var duration: CFTimeInterval = 0
        private var path = ""

        private func motion(_ animation: CAAnimation) -> String? {
            if let group = animation as? CAAnimationGroup, let children = group.animations,
               children.count == 1, let child = children.first { return motion(child) }
            guard let key = (animation as? CAPropertyAnimation)?.keyPath,
                  ["position.x", "transform.translation.x", "bounds.origin.x", "position", "transform"].contains(key)
            else { return nil }
            return key
        }

        func observe(cell: UIView, bar: UIView, carousel: UICollectionView) {
            guard !carousel.bounds.isEmpty, !cell.isHidden,
                  abs(cell.convert(cell.bounds, to: carousel).midX - carousel.bounds.midX) < 1,
                  let label = cell.eeveeFirst(UILabel.self, where: {
                      !$0.isHidden && $0.bounds.width > carousel.bounds.width + 1 &&
                      $0.convert($0.bounds, to: bar).intersects(bar.bounds)
                  }), previous !== label, let value = label.text, !value.isEmpty else { return }
            let layer = label.layer
            let normalized = value.replacingOccurrences(of: "·", with: "•")
            for key in layer.animationKeys() ?? [] {
                guard let animation = layer.animation(forKey: key), animation.duration > 0.5,
                      animation.speed == 1, let motionPath = motion(animation) else { continue }
                let now = CACurrentMediaTime()
                let current = animation.beginTime == 0 ? now : layer.convertTime(animation.beginTime, to: nil)
                let matches = normalized == title && motionPath == path &&
                    abs(width - label.bounds.width) < 1 && abs(duration - animation.duration) < 0.01
                previous = label
                title = normalized
                path = motionPath
                width = label.bounds.width
                duration = animation.duration
                guard matches, start > 0, now - start < duration, abs(current - start) > 0.03,
                      animation.delegate == nil, let copy = animation.copy() as? CAAnimation else {
                    start = current
                    return
                }
                copy.beginTime = layer.convertTime(start, from: nil)
                layer.add(copy, forKey: key)
                MiniPlayerStartupTrace.logConnect("marquee_phase_restored")
                return
            }
        }
    }

    // Catch updates without cell layout, including play/pause, before drawing.
    private func watchRows() {
        guard Self.presentation === self, !nativeRows, rowObserver == nil, stopUpdates == nil else { return }
        rowDeadline = ProcessInfo.processInfo.systemUptime + 8
        if #available(iOS 18.0, *), let bar {
            let link = UIUpdateLink(view: bar)
            link.addAction(to: .beforeCATransactionCommit) { [weak self] link, _ in
                guard let self, self.bar != nil, ProcessInfo.processInfo.systemUptime < self.rowDeadline else {
                    link.isEnabled = false
                    return
                }
                self.checkRows()
            }
            if UserDefaults.debugLoggingEnabled {
                link.addAction(to: .afterCATransactionCommit) { [weak self] _, _ in
                    self?.tracePage()
                }
            }
            stopUpdates = { link.isEnabled = false }
            link.isEnabled = true
            return
        }
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 1000) { [weak self] _, _ in
            guard let self else { return }
            if ProcessInfo.processInfo.systemUptime >= self.rowDeadline || self.bar == nil {
                self.endRowWatch()
                return
            }
            self.checkRows()
        }
        rowObserver = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private func endRowWatch() {
        stopUpdates?()
        stopUpdates = nil
        if let rowObserver { CFRunLoopObserverInvalidate(rowObserver) }
        rowObserver = nil
    }

    static func pagerLaidOut(_ pager: UICollectionView) {
        guard let renderer = presentation, !renderer.nativeRows,
              let bar = renderer.bar, pager.isDescendant(of: bar) else { return }
        renderer.carousel = pager
        if !renderer.didLogPager {
            renderer.didLogPager = true
            MiniPlayerStartupTrace.logConnect("native_pager_layout")
        }
        renderer.checkRows()
    }

    // Layout notifications can nest while Spotify swaps a page. Drain one
    // bounded pass synchronously, without calling layoutIfNeeded on the pager.
    private func finishUpdating() {
        defer {
            pendingCells.removeAll(keepingCapacity: true)
            updating = false
        }
        guard Self.presentation === self, !nativeRows, !pendingCells.isEmpty else { return }
        let cells = pendingCells
        pendingCells.removeAll(keepingCapacity: true)
        UIView.performWithoutAnimation {
            for cell in cells where !cell.isHidden { formatCell(cell) }
        }
    }

    private static func visiblePage(_ cell: UIView, in pager: UICollectionView) -> Bool {
        guard cell.window != nil, !cell.isHidden, cell.alpha > 0.01,
              cell.isDescendant(of: pager), !pager.bounds.isEmpty else { return false }
        let overlap = cell.convert(cell.bounds, to: pager).intersection(pager.bounds)
        return !overlap.isNull && overlap.width > 1 && overlap.height > 1
    }

    private static func drawn(_ label: UILabel, inside page: UIView) -> Bool {
        var current: UIView? = label
        while let item = current, item !== page {
            if item.isHidden || item.alpha <= 0.01 { return false }
            current = item.superview
        }
        return current === page && !label.bounds.isEmpty &&
            label.convert(label.bounds, to: page).intersects(page.bounds)
    }

    // Observe the committed hierarchy, including frames the slower geometry
    // sampler misses. Log only changes, never actual track or device strings.
    private func tracePage() {
        guard Self.presentation === self, !nativeRows, let pager = carousel,
              UserDefaults.debugLoggingEnabled else { return }
        var states: [String] = []
        for page in pager.subviews where Self.isInfoCell(page) && Self.visiblePage(page, in: pager) {
            var stack = page.subviews
            var count = 0
            var joined = false
            var heights: [String] = []
            while let view = stack.popLast() {
                guard !view.isHidden, view.alpha > 0.01 else { continue }
                if let label = view as? UILabel, let value = label.text, !value.isEmpty,
                   (label.font?.pointSize ?? 0) >= 10, Self.drawn(label, inside: page) {
                    if cellEdits.contains(where: { $0.second === label && $0.valid }) { continue }
                    count += 1
                    if let bar {
                        let model = label.convert(label.bounds, to: bar).minY
                        var live = model
                        if let drawn = label.layer.presentation(), let host = bar.layer.presentation() {
                            live = drawn.convert(drawn.bounds, to: host).minY
                        }
                        let key = MiniPlayerLabelEdit.baselineKey
                        let axis = (label.layer.animation(forKey: key) as? CAPropertyAnimation)?.keyPath ?? "none"
                        heights.append(String(format: "%.1f/%.1f", Double(model), Double(live)) + ":\(axis):long=\(label.bounds.width > pager.bounds.width)")
                    }
                    joined = joined || value.contains(" • ") || value.contains(" · ")
                } else { stack.append(contentsOf: view.subviews) }
            }
            states.append("lines=\(count),joined=\(joined),model/live=\(heights.joined(separator: ","))")
        }
        let state = "moving=\(pager.isTracking || pager.isDragging || pager.isDecelerating) pages=[\(states.joined(separator: "|"))]"
        if state != lastFrameState {
            lastFrameState = state
            MiniPlayerStartupTrace.logConnect("committed_rows \(state)")
        }
    }

    private func checkRows() {
        guard Self.presentation === self, !nativeRows, !updating, renderedPort != nil,
              let bar, bar.window != nil, let carousel, carousel.isDescendant(of: bar) else { return }
        updating = true
        defer { finishUpdating() }
        UIView.performWithoutAnimation {
            for cell in carousel.subviews where Self.isInfoCell(cell) && !cell.isHidden {
                formatCell(cell)
                if !carousel.isTracking && !carousel.isDragging && !carousel.isDecelerating {
                    marquee.observe(cell: cell, bar: bar, carousel: carousel)
                }
            }
        }
    }

    // Keep the native paging cell and its scrolling title. Only the temporary
    // two-line local layout needs editing while Connect is loading.
    private func formatCell(_ root: UIView) {
        guard !nativeRows, renderedPort != nil, let bar, root.isDescendant(of: bar) else { return }
        if nativeCaption, let pager = carousel, root.isDescendant(of: pager),
           !Self.visiblePage(root, in: pager) { return }
        if carousel.map({ root.isDescendant(of: $0) }) != true {
            var parent = root.superview
            while let view = parent {
                if let collection = view as? UICollectionView { carousel = collection; break }
                parent = view.superview
            }
        }
        var retained = false
        cellEdits.removeAll { edit in
            guard let label = edit.label, label.isDescendant(of: bar) else {
                edit.restore()
                return true
            }
            guard label.isDescendant(of: root) else { return false }
            if edit.second?.isDescendant(of: root) == true, edit.keep(in: bar) {
                retained = true
                return false
            }
            edit.restore()
            return true
        }
        if retained { return }
        var stack = [root]
        var lines: [UILabel] = []
        while let view = stack.popLast() {
            guard !view.isHidden, view.alpha > 0.01, view !== overlay else { continue }
            if let label = view as? UILabel, let text = label.text, !text.isEmpty,
               let font = label.font, font.pointSize >= 10,
               !font.fontName.lowercased().contains("spoticon") {
                lines.append(label)
            } else {
                stack.append(contentsOf: view.subviews)
            }
        }
        guard lines.count == 2 else { return }
        lines.sort { $0.convert($0.bounds, to: root).midY < $1.convert($1.bounds, to: root).midY }
        // A replacement cell may already hold the right strings, but have
        // zero-sized labels or stale frames until the next layout pass.
        let known = rowPairs.last { pair in
            pair.title != pair.artist &&
            ((lines[0].text == pair.title && lines[1].text == pair.artist) ||
             ((lines[0].bounds.isEmpty || lines[1].bounds.isEmpty) &&
              lines[1].text == pair.title && lines[0].text == pair.artist))
        }
        if let known, lines[1].text == known.title { lines.swapAt(0, 1) }
        let top = lines[0], lower = lines[1]
        let first = top.convert(top.bounds, to: root), next = lower.convert(lower.bounds, to: root)
        let scrollingTitle = first.width > root.bounds.width && first.intersects(root.bounds)
        let laidOut = !first.isEmpty && !next.isEmpty && next.midY - first.midY > 7 &&
            (scrollingTitle || abs(first.minX - next.minX) < 6)
        guard laidOut || known != nil,
              let name = top.text, let by = lower.text, by != renderedPort?.name,
              !name.hasSuffix(" • " + by), !name.hasSuffix(" · " + by) else { return }
        guard !name.isEmpty, !by.isEmpty, top.font != nil else { return }
        let text = NSMutableAttributedString(attributedString: top.attributedText ?? NSAttributedString(string: name))
        let color = lower.textColor ?? UIColor.white.withAlphaComponent(0.7)
        let titleColor = text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
            ?? top.textColor ?? UIColor.white
        text.append(NSAttributedString(string: " • ", attributes: [.foregroundColor: titleColor, .font: top.font as Any]))
        text.append(NSAttributedString(string: by, attributes: [.foregroundColor: color, .font: top.font as Any]))
        let edit = MiniPlayerLabelEdit(top, text: text, second: lower)
        if edit.valid {
            edit.align(in: bar, verifiedPair: known != nil)
            if laidOut && known == nil {
                rowPairs.append(RowPair(title: name, artist: by))
                if rowPairs.count > 4 { rowPairs.removeFirst() }
            }
            top.setNeedsDisplay()
            cellEdits.append(edit)
            MiniPlayerStartupTrace.logConnect("row_combined cached=\(known != nil) laidOut=\(laidOut) y=\(top.convert(top.bounds, to: bar).minY) width=\(Int(first.width))")
        } else { edit.restore() }
    }

    private func restoreCells(in root: UIView? = nil) {
        cellEdits.removeAll { edit in
            if let root, let label = edit.label, !label.isDescendant(of: root) { return false }
            edit.restore()
            return true
        }
    }

    static func cellChanged(_ cell: UIView, reuse: Bool) {
        guard let presentation, !presentation.nativeRows else { return }
        if presentation.updating {
            if !presentation.pendingCells.contains(where: { $0 === cell }) {
                presentation.pendingCells.append(cell)
            }
            return
        }
        presentation.updating = true
        defer { presentation.finishUpdating() }
        UIView.performWithoutAnimation {
            if reuse { presentation.restoreCells(in: cell) }
            else { presentation.formatCell(cell) }
        }
    }

    static var pagingBusy: Bool {
        guard let renderer = presentation, !renderer.nativeRows,
              renderer.renderedPort != nil, renderer.pendingRouteCheck == nil,
              ProcessInfo.processInfo.systemUptime < renderer.rowDeadline,
              let pager = renderer.carousel, pager.window != nil else { return false }
        return pager.isTracking || pager.isDragging || pager.isDecelerating
    }

    static var pagingStamp: String {
        guard let pager = presentation?.carousel else { return "noPager" }
        return "x=\(pager.contentOffset.x) tracking=\(pager.isTracking) drag=\(pager.isDragging) inertia=\(pager.isDecelerating)"
    }

    static func routeAvailable() {
        presentation?.scheduleProbe(remaining: 8)
    }

    private func scheduleProbe(remaining: Int) {
        guard Self.presentation === self, renderedPort != nil else { return }
        remainingProbes = max(remainingProbes, remaining)
        guard pendingProbe == nil, remainingProbes > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, Self.presentation === self, let port = self.renderedPort else { return }
            self.pendingProbe = nil
            self.remainingProbes -= 1
            if self.bar == nil { Self.stop(); return }
            if self.pendingRouteCheck == nil && Port.current() != port {
                self.routeDidChange()
            } else if self.bar?.window != nil, UIApplication.shared.applicationState == .active,
                      self.pendingRouteCheck == nil {
                let route = MiniPlayerLocalRoute.current(matching: port.name, refresh: !Self.pagingBusy && !MiniPlayerBarDelivery.waiting)
                guard Self.presentation === self else { return }
                if route.remote { Self.stop(); return }
                let name = route.name ?? port.name
                if self.outputName.text != name { self.outputName.text = name }
                self.refreshPresentation(sample: true)
            }
            self.scheduleProbe(remaining: 0)
        }
        pendingProbe = work
        let confirmingCaption = !nativeCaption && (1...3).contains(captionSamples)
        let delay = (previousReady || confirmingCaption) ? 60 : (remainingProbes > 18 ? 130 : 340)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
    }

    private func restoreDevice() {
        captionEdit?.restore()
        captionEdit = nil
        buttonEdit?.restore()
        buttonEdit = nil
        buttonGlyph?.restore()
        buttonGlyph = nil
        restoreMasks { _ in true }
    }

    private func refreshPresentation(sample: Bool = false) {
        guard Self.presentation === self, !updating else { return }
        guard let bar, let port = renderedPort else { Self.stop(); return }
        if Self.hasAttachedVideo(in: bar) || Self.remotePlayback {
            Self.stop()
            MiniPlayerStartupTrace.logConnect("video_or_remote_handoff")
            return
        }
        updating = true
        defer { finishUpdating() }
        UIView.performWithoutAnimation {
            let host = Self.contentHost(in: bar)
            if overlay.superview !== host {
                overlay.frame = host.bounds
                host.addSubview(overlay)
            } else if host.subviews.last !== overlay { host.bringSubviewToFront(overlay) }
            overlay.layoutIfNeeded()
            updateOutput(in: bar, host: host, port: port, sample: sample)
        }
    }

    private func updateOutput(in bar: UIView, host: UIView, port: Port, sample: Bool) {
        let buttonRect = outputIcon.convert(outputIcon.bounds, to: host)
        let captionRect = outputName.convert(outputName.bounds, to: host)
        var candidate: UILabel?
        var closeToAnchor = false
        // Do not expose the initial, sliding Connect label (x=35 in the trace).
        func aligned(_ item: UILabel, tolerance: CGFloat = 1) -> Bool {
            let rect = item.convert(item.bounds, to: host)
            guard abs(rect.minX - captionRect.minX) < tolerance, abs(rect.midY - captionRect.midY) < tolerance,
                  rect.intersects(host.bounds), Self.settled(item, in: bar) else { return false }
            if let layer = item.layer.presentation(), let parent = host.layer.presentation() {
                let live = layer.convert(layer.bounds, to: parent)
                guard abs(live.minX - rect.minX) < 1, abs(live.midY - rect.midY) < 1 else { return false }
            }
            return true
        }
        // Let a real button repaint under the fallback before deciding
        // whether our early glyph is still needed.
        if nativeCaption && !checkedIconAfterCaption {
            checkedIconAfterCaption = true
            buttonEdit?.restore()
            buttonEdit = nil
            buttonGlyph?.restore()
            buttonGlyph = nil
        }
        var captionRoot: UIView?
        var stateRoot: UIView?
        var button: UIView?
        var label: UILabel?
        var deviceReady = false
        var targetImage: UIImageView?
        var targetGlyph: UILabel?
        var nativeIcon = Self.hideConnectButton
        var interacting = Self.pagingBusy || MiniPlayerBarDelivery.waiting
        var cells: [UIView] = []
        var stack = bar.subviews
        while let view = stack.popLast() {
            guard view !== overlay else { continue }
            if let controller = view.next as? UIViewController, controller.viewIfLoaded === view,
               Self.classIs(controller, Self.connectInformationClass) { captionRoot = view }
            if Self.classIs(view, Self.connectStateClass) { stateRoot = view }
            guard !view.isHidden, view.alpha > 0.01 else { continue }
            if Self.isConnectButton(view), button == nil {
                let rect = view.convert(view.bounds, to: host)
                if rect.insetBy(dx: -8, dy: -8).contains(CGPoint(x: buttonRect.midX, y: buttonRect.midY)) {
                    button = view
                }
            }
            if let scroll = view as? UICollectionView,
               scroll === carousel || NSStringFromClass(type(of: scroll)).contains("InformationCollectionView") {
                interacting = interacting || scroll.isTracking || scroll.isDragging || scroll.isDecelerating
            }
            if let cell = view as? UICollectionViewCell, Self.isInfoCell(cell) {
                cells.append(cell)
            }
            if let item = view as? UILabel, !item.bounds.isEmpty,
               let stateRoot, item.isDescendant(of: stateRoot),
               item.bounds.width >= 25, item.font.pointSize >= 9 {
                if aligned(item) { label = item }
            }
            if let item = view as? UILabel, (captionEdit?.label !== item || captionEdit?.ownsText != true),
               (captionRoot.map { item.isDescendant(of: $0) } == true || stateRoot.map { item.isDescendant(of: $0) } == true),
               let text = item.text, text.localizedCaseInsensitiveContains(port.name),
               !item.bounds.isEmpty, Self.settled(item, in: bar) {
                if aligned(item, tolerance: 6) {
                    candidate = item
                    closeToAnchor = aligned(item)
                }
            }
            if !Self.hideConnectButton, let button, view.isDescendant(of: button),
               view is UIImageView || view is UILabel {
                let rect = view.convert(view.bounds, to: host)
                if abs(rect.midX - buttonRect.midX) < 4, abs(rect.midY - buttonRect.midY) < 4,
                   (14...32).contains(rect.width), (14...32).contains(rect.height),
                   Self.settled(view, in: bar) {
                    if let image = view as? UIImageView, image.image != nil {
                        targetImage = image
                        if !(buttonEdit?.view === image && buttonEdit?.valid == true),
                           Self.green(image.tintColor, in: image) { nativeIcon = true }
                    } else if let glyph = view as? UILabel, glyph.text?.count == 1,
                              glyph.font.fontName.lowercased().contains("spoticon") {
                        targetGlyph = glyph
                        if !(buttonGlyph?.label === glyph && buttonGlyph?.ownsText == true),
                           glyph.text == port.icon, Self.green(glyph.textColor, in: glyph) { nativeIcon = true }
                    }
                }
            }
            stack.append(contentsOf: view.subviews)
        }

        if sample && UserDefaults.debugLoggingEnabled {
            MiniPlayerLocalRoute.describe("captionRoot", captionRoot?.next)
            MiniPlayerLocalRoute.describe("stateView", stateRoot)
            MiniPlayerLocalRoute.describe("button", button)
            MiniPlayerLocalRoute.describe("pager", carousel)
            MiniPlayerLocalRoute.describe("cell", cells.first)
            let state = "state=\(stateRoot != nil) caption=\(captionRoot != nil) emptySlot=\(label != nil) candidate=\(candidate != nil) aligned=\(closeToAnchor) image=\(targetImage != nil) glyph=\(targetGlyph != nil) readyIcon=\(nativeIcon) waiting=\(MiniPlayerBarDelivery.waiting)"
            if lastParts != state {
                lastParts = state
                MiniPlayerStartupTrace.logConnect("native_parts \(state)")
            }
        }
        if let candidate, !interacting, pendingRouteCheck == nil {
            let point = candidate.convert(candidate.bounds, to: host).origin
            if captionSamples == 0 || abs(lastCaptionPoint.x - point.x) >= 0.5 ||
                abs(lastCaptionPoint.y - point.y) >= 0.5 {
                lastCaptionPoint = point
                captionSamples = 0
            }
            if sample { captionSamples += 1 }
            deviceReady = captionSamples >= (closeToAnchor ? 2 : 4)
        } else {
            captionSamples = 0
        }
        // Make the text handoff independent of the button's fade. Never hide
        // the information controller or any of its paging/gesture ancestors.
        if !nativeRows {
            for cell in cells { formatCell(cell) }
        }
        // A recycled cell can remain attached and overlap the bar's bounds
        // even though the pager clips it. Only the actual page can veto release.
        if !nativeRows && !interacting && candidate != nil, let pager = carousel,
           !pager.bounds.isEmpty, cells.contains(where: { Self.visiblePage($0, in: pager) }) {
            cellEdits.removeAll { edit in
                guard let top = edit.label, let bottom = edit.second,
                      let page = cells.first(where: { top.isDescendant(of: $0) }),
                      bottom.isDescendant(of: page), page.isDescendant(of: pager),
                      Self.visiblePage(page, in: pager) else {
                    edit.restore()
                    return true
                }
                return false
            }
        }
        let editingVisibleTitle = cellEdits.contains { edit in
            guard let pager = carousel, let top = edit.label, let bottom = edit.second,
                  edit.valid, let page = cells.first(where: { top.isDescendant(of: $0) }),
                  Self.visiblePage(page, in: pager), Self.drawn(top, inside: page),
                  Self.drawn(bottom, inside: page) else { return false }
            return true
        }
        if sample && UserDefaults.debugLoggingEnabled && !nativeRows {
            let gate = "candidate=\(candidate != nil) samples=\(min(4, captionSamples)) editing=\(editingVisibleTitle) edits=\(cellEdits.count) interacting=\(interacting) icon=\(nativeIcon)"
            if gate != lastGateState {
                lastGateState = gate
                MiniPlayerStartupTrace.logConnect("caption_gate \(gate)")
            }
        }
        if deviceReady && !nativeCaption {
            nativeCaption = true
            MiniPlayerStartupTrace.logConnect("native_caption_ready")
        }
        let visiblePageReady = carousel.map { pager in
            cells.contains { Self.visiblePage($0, in: pager) }
        } ?? false
        if nativeCaption && !nativeRows && !interacting && !editingVisibleTitle && visiblePageReady {
            if let carousel {
                for cell in cells { marquee.observe(cell: cell, bar: bar, carousel: carousel) }
            }
            nativeRows = true
            endRowWatch()
            restoreCells()
            rowPairs.removeAll()
            MiniPlayerStartupTrace.logConnect("native_title_ready")
        }
        if nativeCaption || captionEdit?.label !== label || captionEdit?.valid != true {
            captionEdit?.restore()
            captionEdit = nil
        }
        if !nativeCaption, captionEdit == nil, let label, (label.text ?? "").isEmpty,
           let value = outputName.text, !value.isEmpty {
            let text = NSAttributedString(string: value, attributes: [
                .foregroundColor: Self.stockGreen, .font: label.font as Any
            ])
            captionEdit = MiniPlayerLabelEdit(label, text: text)
        }
        let directName = captionEdit?.ownsText == true
        caption.isHidden = nativeCaption || directName

        if nativeIcon || buttonEdit?.view !== targetImage || buttonEdit?.valid != true {
            buttonEdit?.restore()
            buttonEdit = nil
        }
        if nativeIcon || buttonGlyph?.label !== targetGlyph || buttonGlyph?.valid != true {
            buttonGlyph?.restore()
            buttonGlyph = nil
        }
        if !nativeCaption, !nativeIcon, buttonEdit == nil, buttonGlyph == nil {
            if let targetImage, let image = outputIcon.image {
                buttonEdit = MiniPlayerIconEdit(targetImage, image: image, color: Self.stockGreen)
            } else if let targetGlyph {
                let text = NSAttributedString(string: port.icon, attributes: [
                    .foregroundColor: Self.stockGreen, .font: targetGlyph.font as Any
                ])
                buttonGlyph = MiniPlayerLabelEdit(targetGlyph, text: text)
            }
        }
        let directIcon = buttonEdit?.valid == true || buttonGlyph?.ownsText == true
        // If the native button fades midway through launch, keep the
        // fallback aligned with its slot until the glyph is opaque again.
        let showNativeIcon = nativeIcon && (nativeCaption || targetGlyph?.text == port.icon)
        outputIcon.isHidden = Self.hideConnectButton || showNativeIcon || directIcon
        let coverName = caption.isHidden ? nil : (captionRoot ?? stateRoot)
        let coverIcon = outputIcon.isHidden ? nil : (button ?? Self.nativeOutputButton(in: bar))
        restoreMasks { $0 !== coverName && $0 !== coverIcon }
        if let coverName, !cells.contains(where: { $0.isDescendant(of: coverName) }) { mask(coverName) }
        if let coverIcon, !cells.contains(where: { $0.isDescendant(of: coverIcon) }) { mask(coverIcon) }

        if UserDefaults.debugLoggingEnabled {
            let nameMode = nativeCaption ? "spotify" : (directName ? "nativeLabel" : "fallback")
            let iconMode = Self.hideConnectButton ? "hidden" : (showNativeIcon ? "spotify" : (directIcon ? "nativeGlyph" : "fallback"))
            let status = "carousel=native cells=\(cells.count) combined=\(cellEdits.count) caption=\(nameMode) icon=\(iconMode) dragging=\(interacting)"
            if status != lastProbeState {
                lastProbeState = status
                MiniPlayerStartupTrace.logConnect("output_parts \(status)")
            }
        }
        let ready = nativeRows && nativeIcon && !interacting && pendingRouteCheck == nil
        if !ready { previousReady = false }
        if sample && ready {
            if previousReady {
                Self.stop()
                MiniPlayerStartupTrace.logConnect("stable_output_external_handoff")
            } else {
                previousReady = true
                remainingProbes = max(remainingProbes, 1)
            }
        }
    }

    private static func settled(_ view: UIView, in bar: UIView) -> Bool {
        var ancestor: UIView? = view
        while let item = ancestor, item !== bar {
            if item.isHidden || item.alpha <= 0.95 || (item.layer.presentation()?.opacity ?? 1) <= 0.95 { return false }
            ancestor = item.superview
        }
        return true
    }

    private static func green(_ color: UIColor?, in view: UIView) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard let color, color.resolvedColor(with: view.traitCollection).getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        return a > 0.95 && g > r + 0.2 && g > b + 0.15
    }

    private func mask(_ view: UIView) {
        let entry: MaskedView
        if let existing = maskedViews.first(where: { $0.view === view }) {
            entry = existing
        } else {
            entry = MaskedView(view)
            maskedViews.append(entry)
        }
        guard view.layer.mask !== entry.mask else { return }
        // Mask the native drawing while leaving its layout, hit testing and actions in place.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.layer.mask = entry.mask
        CATransaction.commit()
    }

    private func restoreMasks(where shouldRestore: (UIView) -> Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskedViews.removeAll { entry in
            guard let view = entry.view else { return true }
            guard shouldRestore(view) else { return false }
            if view.layer.mask === entry.mask { view.layer.mask = entry.previousMask }
            return true
        }
        CATransaction.commit()
    }

    private func restoreNativeViews() {
        endRowWatch()
        pendingProbe?.cancel()
        pendingProbe = nil
        pendingRouteCheck?.cancel()
        UIView.performWithoutAnimation {
            restoreCells()
            restoreDevice()
            overlay.removeFromSuperview()
        }
    }

    private static func classIs(_ object: NSObject, _ cls: AnyClass?) -> Bool {
        guard let cls else { return false }
        return object.isKind(of: cls)
    }

    private static func isConnectButton(_ view: UIView) -> Bool {
        view.accessibilityIdentifier == "mobile-nowplaying-connect-button"
            || connectButtonClasses.contains { view.isKind(of: $0) }
    }

    private static func isNativeControl(_ view: UIView) -> Bool {
        isConnectButton(view) || classIs(view, connectStateClass)
    }

    fileprivate static func nativeOutputButton(in bar: UIView) -> UIView? {
        bar.eeveeFirst(UIView.self) { $0.accessibilityIdentifier == "mobile-nowplaying-connect-button" }
            ?? bar.eeveeFirst(UIView.self, where: isConnectButton)
    }

    private static func controlFrame(_ view: UIView?, in bar: UIView) -> CGRect? {
        guard let view, !view.bounds.isEmpty else { return nil }
        let rect = view.convert(view.bounds, to: bar)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard rect.midX > bar.bounds.midX, bar.bounds.contains(center) else { return nil }
        return rect
    }

    static func nativeButtonState(in bar: UIView) -> String {
        guard let button = nativeOutputButton(in: bar) else { return "unavailable" }
        let control = (button as? UIControl) ?? button.eeveeFirst(UIControl.self) { _ in true }
        let enabled = control.map { String($0.isEnabled) } ?? "unknown"
        let glyph = button.eeveeFirst(UIView.self) { view in
            guard !view.bounds.isEmpty, !view.isHidden else { return false }
            if let label = view as? UILabel { return label.text?.isEmpty == false }
            return (view as? UIImageView)?.image != nil
        }
        let content = glyph ?? button
        let color: UIColor? = (glyph as? UILabel)?.textColor ?? content.tintColor
        let resolved = color?.resolvedColor(with: content.traitCollection)
        var white: CGFloat = 0
        var tintAlpha: CGFloat = 0
        var tint = "unknown"
        if resolved?.getWhite(&white, alpha: &tintAlpha) == true {
            tint = String(format: "%.2f/%.2f", white, tintAlpha)
        } else {
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            if resolved?.getRed(&red, green: &green, blue: &blue, alpha: &tintAlpha) == true {
                tint = String(format: "%.2f,%.2f,%.2f/%.2f", red, green, blue, tintAlpha)
            }
        }
        var opacity: Float = 1
        var ancestor: UIView? = content
        while let view = ancestor {
            let layer = view.layer.presentation() ?? view.layer
            opacity *= view.isHidden || layer.isHidden ? 0 : layer.opacity
            ancestor = view.superview
        }
        var interactive = true
        ancestor = control ?? button
        while let view = ancestor {
            interactive = interactive && view.isUserInteractionEnabled
            ancestor = view.superview
        }
        return String(format: "enabled=%@ interactive=%d opacity=%.2f tint=%@ tint_mode=%d glyph=%d",
                      enabled, interactive ? 1 : 0, Double(opacity), tint, content.tintAdjustmentMode.rawValue, glyph == nil ? 0 : 1)
    }

    private static func object(_ receiver: NSObject, _ key: String) -> AnyObject? {
        let selector = NSSelectorFromString(key)
        guard receiver.responds(to: selector) else { return nil }
        return receiver.perform(selector)?.takeUnretainedValue()
    }

    private static func iconFont(size: CGFloat) -> UIFont? {
        if let font = UIFont(name: "spoticon", size: size) { return font }
        guard let url = Bundle.main.privateFrameworksURL?.appendingPathComponent(
            "SpotifyShared.framework/Fonts.bundle/spoticon.ttf"
        ) else { return nil }
        _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        return UIFont(name: "spoticon", size: size)
    }
}

struct MiniPlayerConnectTapTraceHooks: HookGroup {}
struct MiniPlayerStableOutputHooks: HookGroup {}


class MiniPlayerConnectTouchHook: ClassHook<UIWindow> {
    typealias Group = MiniPlayerConnectTapTraceHooks

    @objc(sendEvent:)
    func sendEvent(_ event: UIEvent) {
        MiniPlayerStartupTrace.observeTouch(event, in: target)
        orig.sendEvent(event)
    }
}

class MiniPlayerConnectActionHook: ClassHook<UIApplication> {
    typealias Group = MiniPlayerConnectTapTraceHooks

    @objc(sendAction:to:from:forEvent:)
    func sendAction(_ action: Selector, to receiver: Any?, from sender: Any?, for event: UIEvent?) -> Bool {
        let tap = MiniPlayerStartupTrace.actionTap(from: sender)
        if let tap { MiniPlayerStartupTrace.observeAction(tap: tap, action: action, receiver: receiver, stage: "begin") }
        let handled = orig.sendAction(action, to: receiver, from: sender, for: event)
        if let tap { MiniPlayerStartupTrace.observeAction(tap: tap, action: action, receiver: receiver, stage: "returned handled=\(handled)") }
        return handled
    }
}

class MiniPlayerConnectPresentationHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerConnectTapTraceHooks

    @objc(presentViewController:animated:completion:)
    func present(_ destination: UIViewController, animated: Bool, completion: (() -> Void)?) {
        MiniPlayerStartupTrace.observePresentation(from: target, to: destination)
        orig.present(destination, animated: animated, completion: completion)
    }
}

class MiniPlayerStartupContentHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC18NowPlaying_BarImpl35ContentViewControllerImplementation"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        MiniPlayerStableOutput.contentDidLayOut(target)
    }
}

class MiniPlayerStartupConnectButtonViewHook: ClassHook<UIView> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC23Connect_EntryPointsImpl17ConnectButtonView"

    func didMoveToWindow() {
        orig.didMoveToWindow()
        MiniPlayerStableOutput.nativeControlDidMove(target)
    }
}

class MiniPlayerStartupConnectSwitcherViewHook: ClassHook<UIView> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC23Connect_EntryPointsImpl37ConnectButtonOutputSwitcherViewHolder"

    func didMoveToWindow() {
        orig.didMoveToWindow()
        MiniPlayerStableOutput.nativeControlDidMove(target)
    }
}

class MiniPlayerStartupConnectStateViewHook: ClassHook<UIView> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC23Connect_EntryPointsImpl16ConnectStateView"

    func didMoveToWindow() {
        orig.didMoveToWindow()
        MiniPlayerStableOutput.nativeControlDidMove(target)
    }
}

class MiniPlayerStartupRouteServiceHook: ClassHook<NSObject> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC22Connect_AggregatorImpl24ConnectAggregatorService"

    func provideConnectAggregatorLegacyAPI() -> AnyObject? {
        let requested = ProcessInfo.processInfo.systemUptime
        let source = orig.provideConnectAggregatorLegacyAPI()
        if UserDefaults.debugLoggingEnabled, requested - MiniPlayerLocalRoute.start < 8 {
            let elapsed = Int((requested - MiniPlayerLocalRoute.start) * 1000)
            let duration = Int((ProcessInfo.processInfo.systemUptime - requested) * 1000)
            writeDebugLog("[MiniPlayerStartupTrace] service_request sinceStartMs=\(elapsed) durationMs=\(duration) available=\(source != nil) main=\(Thread.isMainThread)")
        }
        if let source { MiniPlayerLocalRoute.supplied(source) }
        return source
    }
}

class MiniPlayerPagingTraceHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerConnectTapTraceHooks
    static let targetName = "_TtC18NowPlaying_BarImpl25InformationViewController"

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        MiniPlayerStartupTrace.logConnect("native_drag_begin")
        orig.scrollViewWillBeginDragging(scrollView)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        orig.scrollViewDidEndDragging(scrollView, willDecelerate: decelerate)
        MiniPlayerStartupTrace.logConnect("native_drag_end decelerate=\(decelerate)")
    }
}

// Check the newly centred page in the layout pass that replaces the swipe
// preview. The pager may reconfigure a visible cell without laying it out.
struct MiniPlayerStartupPagerGroup: HookGroup {}

class MiniPlayerStartupPagerHook: ClassHook<UICollectionView> {
    typealias Group = MiniPlayerStartupPagerGroup
    static let targetName = "_TtC18NowPlaying_BarImpl25InformationCollectionView"

    func layoutSubviews() {
        orig.layoutSubviews()
        MiniPlayerStableOutput.pagerLaidOut(target)
    }
}

class MiniPlayerStartupCellHook: ClassHook<UICollectionViewCell> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC18NowPlaying_BarImpl15InformationCell"

    func layoutSubviews() {
        orig.layoutSubviews()
        MiniPlayerStableOutput.cellChanged(target, reuse: false)
    }

    func didMoveToSuperview() {
        orig.didMoveToSuperview()
        if target.superview != nil { MiniPlayerStableOutput.cellChanged(target, reuse: false) }
    }

    func didMoveToWindow() {
        orig.didMoveToWindow()
        if target.window != nil { MiniPlayerStableOutput.cellChanged(target, reuse: false) }
    }

    func prepareForReuse() {
        MiniPlayerStableOutput.cellChanged(target, reuse: true)
        orig.prepareForReuse()
    }
}

class MiniPlayerStartupCellV2Hook: ClassHook<UICollectionViewCell> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC18NowPlaying_BarImpl17InformationCellV2"

    func layoutSubviews() {
        orig.layoutSubviews()
        MiniPlayerStableOutput.cellChanged(target, reuse: false)
    }

    func didMoveToSuperview() {
        orig.didMoveToSuperview()
        if target.superview != nil { MiniPlayerStableOutput.cellChanged(target, reuse: false) }
    }

    func didMoveToWindow() {
        orig.didMoveToWindow()
        if target.window != nil { MiniPlayerStableOutput.cellChanged(target, reuse: false) }
    }

    func prepareForReuse() {
        MiniPlayerStableOutput.cellChanged(target, reuse: true)
        orig.prepareForReuse()
    }
}

// Delay only the bar's own local UI callbacks. The aggregator continues
// updating the audio route, playback and every other observer normally.
private enum MiniPlayerBarDelivery {
    private static var queue: [() -> Void] = []
    private static var started: TimeInterval = 0
    private static var idleSince: TimeInterval?
    private static var generation = 0
    private static weak var owner: NSObject?
    private static var output: String?
    static var waiting: Bool { !queue.isEmpty }

    static func deliver(_ kind: String, to observer: NSObject, local: Bool,
                        action: @escaping () -> Void) {
        guard Thread.isMainThread else {
            if UserDefaults.debugLoggingEnabled {
                writeDebugLog("[MiniPlayerStartupTrace] bar_incoming kind=\(kind) off_main=true")
            }
            action()
            return
        }
        if ProcessInfo.processInfo.systemUptime - MiniPlayerLocalRoute.start < 10 {
            MiniPlayerLocalRoute.origin(kind)
        }
        MiniPlayerStartupTrace.logConnect("bar_incoming kind=\(kind) local=\(local) \(MiniPlayerStableOutput.pagingStamp)")
        guard local, waiting || MiniPlayerStableOutput.pagingBusy else {
            if waiting { release("route_change") }
            action()
            return
        }
        let port = AVAudioSession.sharedInstance().currentRoute.outputs.first?.uid
        if waiting && (owner !== observer || port != output || queue.count >= 12) {
            release("context_changed")
        }
        if !waiting {
            started = ProcessInfo.processInfo.systemUptime
            idleSince = nil
            owner = observer
            output = port
            generation += 1
        }
        queue.append(action)
        if queue.count == 1 { poll(generation) }
    }

    private static func poll(_ ticket: Int) {
        guard ticket == generation, waiting else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - started >= 1.25 { release("deadline"); return }
        if MiniPlayerStableOutput.pagingBusy {
            idleSince = nil
        } else if let idle = idleSince {
            // Allow the native track-change notification to follow deceleration.
            if now - idle >= 0.075 { release("settled"); return }
        } else { idleSince = now }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { poll(ticket) }
    }

    private static func release(_ reason: String) {
        let saved = queue
        queue.removeAll()
        owner = nil
        output = nil
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        MiniPlayerStartupTrace.logConnect("bar_delivery reason=\(reason) count=\(saved.count) wait_ms=\(elapsed) \(MiniPlayerStableOutput.pagingStamp)")
        for action in saved { action() }
        MiniPlayerStableOutput.routeAvailable()
    }
}

class MiniPlayerStartupConnectIntegrationHook: ClassHook<NSObject> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC23Connect_EntryPointsImpl37ConnectUINowPlayingBarIntegrationImpl"

    @objc(aggregator:didUpdateLocalDevice:)
    func aggregator(_ aggregator: AnyObject, didUpdateLocalDevice device: AnyObject?) {
        let observer = target
        MiniPlayerBarDelivery.deliver("local", to: observer, local: device != nil) {
            self.orig.aggregator(aggregator, didUpdateLocalDevice: device)
            MiniPlayerLocalRoute.registered(aggregator, observer: observer)
            let hasDevice = device != nil
            let onMain = Thread.isMainThread
            if onMain {
                MiniPlayerLocalRoute.receivedLocal(aggregator, observer: observer, hasDevice: hasDevice)
            }
            DispatchQueue.main.async {
                if !onMain { MiniPlayerLocalRoute.receivedLocal(aggregator, observer: observer, hasDevice: hasDevice) }
                MiniPlayerStartupTrace.logConnect("connect_local_callback")
                MiniPlayerStableOutput.routeAvailable()
            }
        }
    }

    func aggregator(_ aggregator: AnyObject, didUpdateActiveConnectEntity entity: AnyObject?) {
        let received = ProcessInfo.processInfo.systemUptime
        let observer = target
        let local = Thread.isMainThread && MiniPlayerLocalRoute.flag(entity, "isSelf") == true
        MiniPlayerBarDelivery.deliver("active", to: observer, local: local) {
            self.orig.aggregator(aggregator, didUpdateActiveConnectEntity: entity)
            MiniPlayerLocalRoute.registered(aggregator, observer: observer)
            if Thread.isMainThread {
                MiniPlayerStartupTrace.logConnect("connect_entity_callback entity_available=\(entity != nil) delivery_ms=\(Int((ProcessInfo.processInfo.systemUptime - received) * 1000))")
                MiniPlayerStableOutput.activeEntityDidChange(entity)
            } else {
                DispatchQueue.main.async {
                    MiniPlayerStartupTrace.logConnect("connect_entity_callback entity_available=\(entity != nil) delivery_ms=\(Int((ProcessInfo.processInfo.systemUptime - received) * 1000))")
                    MiniPlayerStableOutput.activeEntityDidChange(entity)
                }
            }
        }
    }
}

class MiniPlayerStartupVideoHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC18NowPlaying_BarImpl22BarVideoViewController"

    @objc(videoSurfaceDidAttachVideo:)
    func videoSurfaceDidAttachVideo(_ surface: NSObject) {
        orig.videoSurfaceDidAttachVideo(surface)
        MiniPlayerStableOutput.nativeVideoDidAttach(target)
    }

    @objc(videoSurfaceDidDetachVideo:)
    func videoSurfaceDidDetachVideo(_ surface: NSObject) {
        orig.videoSurfaceDidDetachVideo(surface)
        MiniPlayerStableOutput.nativeVideoDidDetach(target)
    }
}

struct MiniPlayerStartupCoverGroup: HookGroup {}

class MiniPlayerStartupCoverHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerStartupCoverGroup
    static let targetName = "_TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController"

    func viewDidAppear(_ animated: Bool) {
        orig.viewDidAppear(animated)
        MiniPlayerStartupResume.playerAppeared(target)
    }

    func viewDidDisappear(_ animated: Bool) {
        orig.viewDidDisappear(animated)
        MiniPlayerStartupResume.playerDisappeared(target)
    }
}

struct MiniPlayerStartupResumeGroup: HookGroup {}

class MiniPlayerStartupCompactPanHook: ClassHook<NSObject> {
    typealias Group = MiniPlayerStartupResumeGroup
    static let targetName = "_TtC19MainUI_TabBarUIImpl25CompactGestureCoordinator"

    @objc(handlePresentPan:)
    func handlePresentPan(_ pan: UIPanGestureRecognizer) {
        let handingOff = MiniPlayerStartupResume.beginPlayerPan(pan)
        orig.handlePresentPan(pan)
        if handingOff { MiniPlayerStartupResume.endPlayerPanHandoff() }
        MiniPlayerStartupResume.observePlayerPan(pan)
    }
}

class MiniPlayerStartupExpandPanHook: ClassHook<NSObject> {
    typealias Group = MiniPlayerStartupResumeGroup
    static let targetName = "_TtC19MainUI_TabBarUIImpl18GestureCoordinator"

    @objc(handleExpandPan:)
    func handleExpandPan(_ pan: UIPanGestureRecognizer) {
        let handingOff = MiniPlayerStartupResume.beginPlayerPan(pan)
        orig.handleExpandPan(pan)
        if handingOff { MiniPlayerStartupResume.endPlayerPanHandoff() }
        MiniPlayerStartupResume.observePlayerPan(pan)
    }
}

class MiniPlayerStartupBarHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerStartupResumeGroup
    static let targetName = "_TtC18NowPlaying_BarImpl27NowPlayingBarViewController"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard let view = target.viewIfLoaded, view.window != nil, !view.bounds.isEmpty else { return }
        MiniPlayerStartupResume.observeBar(target, view: view)
        MiniPlayerStableOutput.barDidLayOut(view)
    }

    func viewDidAppear(_ animated: Bool) {
        orig.viewDidAppear(animated)
        if let view = target.viewIfLoaded {
            MiniPlayerStartupResume.observeBar(target, view: view)
            MiniPlayerStableOutput.barDidAppear(view)
        }
    }
}
