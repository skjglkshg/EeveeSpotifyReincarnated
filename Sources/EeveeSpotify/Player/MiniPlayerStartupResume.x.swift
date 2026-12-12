import AVFoundation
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
        MiniPlayerStartupResumeGroup().activate()
        MiniPlayerStableOutputHooks().activate()
        if UserDefaults.debugLoggingEnabled {
            MiniPlayerConnectTapTraceHooks().activate()
        }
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
                if hidden, playerPan == nil {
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
        writeDebugLog("[MiniPlayerStartupTrace] connect_timeline version=5")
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
        guard now - trace.startedAt < 15 else { return }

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

    private func sample() {
        guard let bar, UserDefaults.debugLoggingEnabled else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        guard elapsed < 15 || !pendingTaps.isEmpty else { return }
        if let window = bar.window {
            let stamp = Int(elapsed * 1000)
            sampleConnectPresentation(in: window, stamp: stamp)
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
        } else if elapsed >= 15 {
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
    private let title = UILabel()
    private let artist = UILabel()
    private let outputName = UILabel()
    private let outputIcon = UIImageView()
    private let captionIcon = UIImageView()
    private let caption = UIStackView()
    private let iconFont: UIFont?
    private let titleColor: UIColor
    private let artistColor: UIColor
    private var renderedTrack: Track?
    private var renderedPort: Port?
    private var maskedViews: [MaskedView] = []
    private var routeObserver: NSObjectProtocol?
    private var pendingRouteCheck: DispatchWorkItem?
    private var pendingProbe: DispatchWorkItem?
    private var remainingProbes = 0
    private var nativeRows = false
    private var previousReady = false
    private var previousIconReady = false
    private var lastProbeState: String?
    private let watchedGestures = NSHashTable<UIGestureRecognizer>.weakObjects()
    private var swipeTime: TimeInterval = 0
    private var swipeLeft = true

    static func isTemporary(_ view: UIView) -> Bool {
        guard let presentation else { return false }
        return view.isDescendant(of: presentation.overlay)
    }

    static func observe(_ state: NSObject?, duringLaunch: Bool) {
        guard duringLaunch || presentation != nil,
              let state, let newTrack = Track(state: state), track != newTrack else { return }
        track = newTrack
        if let presentation {
            presentation.previousReady = false
            if presentation.nativeRows { presentation.renderedTrack = newTrack }
            else { presentation.renderTrack(newTrack) }
            presentation.scheduleProbe(remaining: 6)
            if presentation.renderedPort == nil { presentation.refreshPresentation() }
        }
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
            return label.text == track.title && !rect.isEmpty && bounds.intersects(rect)
                && rect.minX >= bounds.minX + 35 && rect.minX <= bounds.minX + 100
        }
        let left = titleLabel.map { $0.convert($0.bounds, to: host).minX - bounds.minX }
            ?? min(max(playRight + 28, 56), 72)
        guard bounds.width - iconRight - left >= 50 else { return }

        let renderer = MiniPlayerStableOutput(
            bar: bar, host: host, titleLabel: titleLabel, textLeft: left,
            iconRight: iconRight, iconCenterY: centerY
        )
        presentation = renderer
        renderer.renderedTrack = track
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
        presentation.mask(view)
        presentation.scheduleProbe(remaining: 5)
    }

    static func activeEntityDidChange(_ entity: NSObject?) {
        let selector = Selector(("isSelf"))
        let isLocal: Bool?
        if let entity, let method = class_getInstanceMethod(type(of: entity), selector),
           let encoding = method_getTypeEncoding(method), String(cString: encoding) == "B16@0:8" {
            typealias Getter = @convention(c) (NSObject, Selector) -> Bool
            let getIsSelf = unsafeBitCast(method_getImplementation(method), to: Getter.self)
            isLocal = getIsSelf(entity, selector)
        } else {
            isLocal = nil
        }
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
        let color = titleLabel?.textColor ?? UIColor.white
        titleColor = color
        artistColor = color.withAlphaComponent(0.70)
        super.init()
        let textFont = titleLabel?.font ?? UIFont(name: "SpotifyMixUI-Regular", size: 14) ?? .systemFont(ofSize: 14)
        artist.font = textFont
        artist.textColor = artistColor
        artist.lineBreakMode = .byTruncatingTail
        title.font = textFont
        title.lineBreakMode = .byTruncatingTail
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
        let labels = UIStackView(arrangedSubviews: [title, artist, caption])
        labels.axis = .vertical
        labels.clipsToBounds = true
        labels.spacing = 1
        artist.isHidden = true
        captionIcon.translatesAutoresizingMaskIntoConstraints = false
        overlay.frame = host.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.isUserInteractionEnabled = false
        overlay.accessibilityElementsHidden = true
        labels.translatesAutoresizingMaskIntoConstraints = false
        outputIcon.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(labels)
        overlay.addSubview(outputIcon)
        host.addSubview(overlay)
        let captionHeight = captionIcon.heightAnchor.constraint(equalToConstant: 12)
        captionHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            captionIcon.widthAnchor.constraint(equalToConstant: 12),
            captionHeight,
            outputIcon.widthAnchor.constraint(equalToConstant: Self.iconSize),
            outputIcon.heightAnchor.constraint(equalToConstant: Self.iconSize),
            labels.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: textLeft),
            labels.centerYAnchor.constraint(equalTo: outputIcon.centerYAnchor),
            labels.trailingAnchor.constraint(equalTo: outputIcon.leadingAnchor, constant: -12),
            outputIcon.centerXAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -iconRight),
            outputIcon.centerYAnchor.constraint(equalTo: overlay.centerYAnchor, constant: iconCenterY)
        ])
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.routeDidChange() }
    }

    deinit {
        pendingRouteCheck?.cancel()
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

    private func renderTrack(_ track: Track) {
        renderedTrack = track
        let local = renderedPort == nil
        let showArtist = local && !track.artist.isEmpty
        artist.text = showArtist ? track.artist : nil
        if artist.isHidden == showArtist { artist.isHidden = !showArtist }
        let text = NSMutableAttributedString(string: track.title, attributes: [.foregroundColor: titleColor])
        if !local, !track.artist.isEmpty {
            text.append(NSAttributedString(string: " • " + track.artist, attributes: [.foregroundColor: artistColor]))
        }
        // Before Connect is ready, only animate a confirmed track change that
        // follows an actual horizontal swipe. A tap, auto-advance or route
        // switch must not synthesize a transition.
        if !nativeRows, swipeTime > 0, ProcessInfo.processInfo.systemUptime - swipeTime < 0.85,
           title.attributedText?.string != text.string, !UIAccessibility.isReduceMotionEnabled {
            let transition = CATransition()
            transition.type = .push
            transition.subtype = swipeLeft ? .fromRight : .fromLeft
            transition.duration = 0.24
            transition.timingFunction = CAMediaTimingFunction(name: .easeOut)
            title.layer.add(transition, forKey: "eevee.trackSwipe")
            MiniPlayerStartupTrace.logConnect("temporary_title_swipe")
        }
        swipeTime = 0
        title.attributedText = text
    }

    private func renderPort(_ port: Port?) {
        guard Self.presentation === self, renderedPort != port else { return }
        pendingProbe?.cancel()
        pendingProbe = nil
        previousReady = false
        previousIconReady = false
        remainingProbes = 0
        lastProbeState = nil
        swipeTime = 0
        if nativeRows {
            // Keep the two-row disconnect fallback if the local title is still combined.
            if port != nil || nativeTrackLabelsAreReady() { Self.stop(); return }
            nativeRows = false
            title.superview?.isHidden = false
        }
        renderedPort = port
        UIView.performWithoutAnimation {
            // A route change can leave the track unchanged. Rebuild both rows
            // before waiting for Spotify to supply its own title and artist.
            if let renderedTrack { renderTrack(renderedTrack) }
            outputName.text = port?.name
            if caption.isHidden != (port == nil) { caption.isHidden = port == nil }
            outputIcon.isHidden = port == nil || Self.hideConnectButton
            guard let port else {
                restoreMasks(where: Self.isNativeControl)
                overlay.layoutIfNeeded()
                bar?.setNeedsLayout()
                writeDebugLog("[MiniPlayerStartup] stable_output_local rows=\(artist.isHidden ? 1 : 2)")
                refreshPresentation()
                return
            }
            let symbol: String
            switch port.icon {
            case "\u{F553}": symbol = "airplay.audio"
            case "\u{F3D8}": symbol = "car"
            default: symbol = "headphones"
            }
            outputIcon.image = image(port.icon, size: Self.iconSize, fallback: symbol)
            captionIcon.image = image(port.captionIcon, size: 12, fallback: symbol)
            bar?.layoutIfNeeded()
            maskNativeViews()
            scheduleProbe(remaining: 40)
        }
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

    private func refreshPresentation() {
        guard Self.presentation === self else { return }
        guard let bar else { Self.stop(); return }
        if Self.hasAttachedVideo(in: bar) {
            Self.stop()
            writeDebugLog("[MiniPlayerStartup] stable_output_video_handoff")
        } else if renderedPort == nil, nativeTrackLabelsAreReady() {
            Self.stop()
            writeDebugLog("[MiniPlayerStartup] stable_output_local_handoff")
        } else {
            maskNativeViews()
        }
    }

    // Observe Spotify's recognizers without installing a competing recognizer,
    // changing delegates or taking over scrolling.
    private func watchSwipes(in view: UIView) {
        guard !nativeRows, let gestures = view.gestureRecognizers else { return }
        for gesture in gestures where gesture is UIPanGestureRecognizer || gesture is UISwipeGestureRecognizer {
            guard !watchedGestures.contains(gesture) else { continue }
            watchedGestures.add(gesture)
            gesture.addTarget(self, action: #selector(observeSwipe(_:)))
        }
    }

    private func unwatchSwipes() {
        for gesture in watchedGestures.allObjects {
            gesture.removeTarget(self, action: #selector(observeSwipe(_:)))
        }
        watchedGestures.removeAllObjects()
    }

    @objc private func observeSwipe(_ gesture: UIGestureRecognizer) {
        guard Self.presentation === self, !nativeRows, let bar, let source = gesture.view,
              source.isDescendant(of: bar) else { return }
        if gesture.state == .cancelled || gesture.state == .failed { swipeTime = 0; return }
        if let pan = gesture as? UIPanGestureRecognizer {
            let delta = pan.translation(in: bar)
            guard abs(delta.x) > 6, abs(delta.x) > abs(delta.y) else { return }
            swipeLeft = delta.x < 0
        } else if let swipe = gesture as? UISwipeGestureRecognizer {
            guard swipe.direction == .left || swipe.direction == .right else { return }
            swipeLeft = swipe.direction == .left
        } else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - swipeTime > 0.85 {
            MiniPlayerStartupTrace.logConnect("horizontal_swipe temporary=true")
            scheduleProbe(remaining: 6)
        }
        swipeTime = now
    }

    // Probe only while the startup display covers native content. Delayed
    // callbacks can restart a short check even after the initial window.
    private func scheduleProbe(remaining: Int) {
        guard Self.presentation === self, renderedPort != nil else { return }
        remainingProbes = max(remainingProbes, remaining)
        guard pendingProbe == nil, remainingProbes > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, Self.presentation === self else { return }
            self.pendingProbe = nil
            self.remainingProbes -= 1
            self.probeNativeOutput()
        }
        pendingProbe = work
        let confirming = previousReady && (!nativeRows || previousIconReady)
        let delay = confirming ? 60 : (remainingProbes > 20 ? 160 : 350)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
    }

    private func probeNativeOutput() {
        guard let bar, let port = renderedPort, let track = renderedTrack else { return }
        guard bar.window != nil, UIApplication.shared.applicationState == .active else {
            previousReady = false
            previousIconReady = false
            return
        }
        if Self.hasAttachedVideo(in: bar) || Self.remotePlayback { Self.stop(); return }
        guard pendingRouteCheck == nil, Port.current() == port else {
            previousReady = false
            previousIconReady = false
            scheduleProbe(remaining: 0)
            return
        }
        let host = Self.contentHost(in: bar)
        let nameRect = outputName.convert(outputName.bounds, to: host)
        let titleRect = title.convert(title.bounds, to: host)
        let iconRect = outputIcon.convert(outputIcon.bounds, to: host)
        var hasTitle = nativeRows
        var hasDevice = nativeRows
        var hasIcon = Self.hideConnectButton
        var titleFound = false
        var deviceFound = false
        var hasInformation = false
        var hasConnectInfo = false
        var stack = bar.subviews
        while let view = stack.popLast() {
            // Ignore our layer masks, but never accept our own fallback as proof.
            guard view !== overlay, !view.isHidden, view.alpha > 0.95,
                  (view.layer.presentation()?.opacity ?? 1) > 0.95 else { continue }
            if let controller = view.next as? UIViewController {
                if Self.classIs(controller, Self.informationClass) { hasInformation = true }
                if Self.classIs(controller, Self.connectInformationClass) { hasConnectInfo = true }
            }
            if !hasIcon, Self.isNativeControl(view), !iconRect.isEmpty {
                hasIcon = nativeIconReady(view, in: host, target: iconRect, port: port)
            }
            if let label = view as? UILabel, !nativeRows, !label.bounds.isEmpty, let value = label.text {
                let frame = label.convert(label.bounds, to: host)
                if value == track.title || value.hasPrefix(track.title + " • ")
                    || value.hasPrefix(track.title + " · ") {
                    titleFound = true
                    if !titleRect.isEmpty, abs(frame.minY - titleRect.minY) < 5,
                       abs(frame.minX - titleRect.minX) < 6 { hasTitle = true }
                }
                if value.localizedCaseInsensitiveContains(port.name) {
                    deviceFound = true
                    if !nameRect.isEmpty, abs(frame.midY - nameRect.midY) < 5,
                       abs(frame.minX - nameRect.minX) < 22 { hasDevice = true }
                }
            }
            stack.append(contentsOf: view.subviews)
        }
        if UserDefaults.debugLoggingEnabled {
            let state = "title=\(hasTitle) device=\(hasDevice) icon=\(hasIcon)"
                + " titleFound=\(titleFound) deviceFound=\(deviceFound) info=\(hasInformation)"
                + " connectInfo=\(hasConnectInfo) nativeRows=\(nativeRows) gestures=\(watchedGestures.count)"
            if state != lastProbeState {
                lastProbeState = state
                MiniPlayerStartupTrace.logConnect("native_ready \(state)")
            }
        }
        let interacting = watchedGestures.allObjects.contains { $0.state == .began || $0.state == .changed }
        let ready = hasTitle && hasDevice && !interacting && title.layer.animation(forKey: "eevee.trackSwipe") == nil
            && ProcessInfo.processInfo.systemUptime - swipeTime > 0.4
        if ready && previousReady {
            if hasIcon && previousIconReady {
                Self.stop()
                writeDebugLog("[MiniPlayerStartup] stable_output_external_handoff")
                return
            }
            if !nativeRows {
                // Leave the small icon alone while Spotify finishes its fade.
                // Song paging is now entirely handled by the native controller.
                nativeRows = true
                unwatchSwipes()
                UIView.performWithoutAnimation {
                    title.superview?.isHidden = true
                    restoreMasks { !Self.isNativeControl($0) }
                    maskNativeViews()
                }
                writeDebugLog("[MiniPlayerStartup] stable_output_rows_handoff")
            }
        }
        if ready && (!previousReady || (hasIcon && !previousIconReady)) {
            remainingProbes = max(remainingProbes, 1)
        }
        previousReady = ready
        previousIconReady = hasIcon
        scheduleProbe(remaining: 0)
    }

    private func nativeIconReady(_ root: UIView, in host: UIView, target: CGRect, port: Port) -> Bool {
        var stack = [root]
        while let view = stack.popLast() {
            guard !view.isHidden, view.alpha > 0.95,
                  (view.layer.presentation()?.opacity ?? 1) > 0.95 else { continue }
            let frame = view.convert(view.bounds, to: host)
            if !frame.isEmpty, abs(frame.midX - target.midX) < 4, abs(frame.midY - target.midY) < 4 {
                let color: UIColor?
                if let label = view as? UILabel, label.text == port.icon { color = label.textColor }
                else if let image = view as? UIImageView, image.image != nil { color = image.tintColor }
                else { color = nil }
                if let color {
                    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                    if color.resolvedColor(with: view.traitCollection).getRed(&red, green: &green, blue: &blue, alpha: &alpha),
                       alpha > 0.95, green > red + 0.2, green > blue + 0.15 { return true }
                }
            }
            stack.append(contentsOf: view.subviews)
        }
        return false
    }

    private func nativeTrackLabelsAreReady() -> Bool {
        guard let bar, bar.window != nil, let track = renderedTrack else { return false }

        // One traversal, pruning hidden branches and our own labels. Layer masks
        // intentionally do not count: those are removed in the same handoff.
        var titleY: CGFloat?
        var artistY: CGFloat?
        var stack = bar.subviews
        while let view = stack.popLast() {
            guard view !== overlay, !view.isHidden, view.alpha > 0.01 else { continue }
            guard let label = view as? UILabel else {
                stack.append(contentsOf: view.subviews)
                continue
            }
            guard let text = label.text, text == track.title || text == track.artist else { continue }
            let frame = label.convert(label.bounds, to: bar)
            guard !frame.isEmpty, frame.intersects(bar.bounds) else { continue }
            if text == track.title {
                if track.artist.isEmpty { return true }
                titleY = min(titleY ?? frame.midY, frame.midY)
            }
            if text == track.artist { artistY = max(artistY ?? frame.midY, frame.midY) }
            if let titleY, let artistY, artistY > titleY { return true }
        }
        return false
    }

    private func maskNativeViews() {
        // layoutIfNeeded can synchronously hand the bar back to Spotify.
        guard Self.presentation === self, let bar else { return }
        let host = Self.contentHost(in: bar)
        if overlay.superview !== host {
            overlay.frame = host.bounds
            host.addSubview(overlay)
        } else if host.subviews.last !== overlay {
            host.bringSubviewToFront(overlay)
        }
        if maskedViews.contains(where: { $0.view?.isDescendant(of: bar) != true }) {
            restoreMasks { !$0.isDescendant(of: bar) }
        }
        watchSwipes(in: bar)
        for view in bar.subviews { maskNativeControls(in: view) }
    }

    private func maskNativeControls(in view: UIView) {
        guard view !== overlay else { return }
        watchSwipes(in: view)
        if Self.isNativeControl(view) {
            if renderedPort != nil { mask(view) }
            return
        }
        if nativeRows {
            for child in view.subviews { maskNativeControls(in: child) }
            return
        }
        if let controller = view.next as? UIViewController, controller.viewIfLoaded === view,
           Self.classIs(controller, Self.informationClass) || Self.classIs(controller, Self.connectInformationClass) {
            if let scroller = view.eeveeFirst(UIScrollView.self, where: { _ in true }) {
                watchSwipes(in: scroller)
            }
            mask(view)
            return
        }
        if let label = view as? UILabel, let track = renderedTrack, let text = label.text,
           text == track.title || text == track.artist || text == renderedPort?.name
                || text.hasPrefix(track.title + " • ") || text.hasPrefix(track.title + " · "),
           let bar, let titleRegion = title.superview {
            let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: bar)
            let region = titleRegion.convert(titleRegion.bounds, to: bar).insetBy(dx: -4, dy: -8)
            if region.contains(center) {
                mask(view)
                return
            }
        }
        for child in view.subviews { maskNativeControls(in: child) }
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
        pendingProbe?.cancel()
        pendingProbe = nil
        pendingRouteCheck?.cancel()
        unwatchSwipes()
        UIView.performWithoutAnimation {
            restoreMasks { _ in true }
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

struct MiniPlayerStableOutputHooks: HookGroup {}

struct MiniPlayerConnectTapTraceHooks: HookGroup {}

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

class MiniPlayerStartupConnectIntegrationHook: ClassHook<NSObject> {
    typealias Group = MiniPlayerStableOutputHooks
    static let targetName = "_TtC23Connect_EntryPointsImpl37ConnectUINowPlayingBarIntegrationImpl"

    func aggregator(_ aggregator: NSObject, didUpdateActiveConnectEntity entity: NSObject?) {
        let received = ProcessInfo.processInfo.systemUptime
        orig.aggregator(aggregator, didUpdateActiveConnectEntity: entity)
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
