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
            MiniPlayerDevicePickerTrace.activate()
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
            if !handedOff { backdrop?.restore() }
        }
        backdrop = nil
        if view != nil {
            writeDebugLog("[MiniPlayerStartup] \(handedOff ? "original_bar_handoff" : "early_bar_ended")")
        }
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
        writeDebugLog("[MiniPlayerStartupTrace] connect_timeline version=4")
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
            guard !view.isHidden, view.alpha > 0.01, !view.bounds.isEmpty else { return false }
            let values = [(view as? UILabel)?.text, view.accessibilityLabel, view.accessibilityValue].compactMap { $0 }
            return values.contains { value in names.contains { value.localizedCaseInsensitiveContains($0) } }
        } != nil
        return "local=\(local) barVisible=\(visible) outputNameInBar=\(matchingLabel)"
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

private final class MiniPlayerStableOutput {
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
    private static var lastConnectEntityState: String?

    private weak var bar: UIView?
    private let overlay = UIView()
    private let title = UILabel()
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

    static func observe(_ state: NSObject?, duringLaunch: Bool) {
        guard duringLaunch || presentation != nil,
              let state, let newTrack = Track(state: state), track != newTrack else { return }
        track = newTrack
        presentation?.renderTrack(newTrack)
    }

    static func prepare(in bar: UIView, play: UIView?) {
        guard presentation == nil, !remotePlayback, let track, let port = Port.current() else { return }
        let bounds = bar.bounds
        guard bounds.width >= 200, (35...100).contains(bounds.height) else { return }

        let playRect = controlFrame(play, in: bar)
        let playRight = playRect.map { bounds.maxX - $0.midX } ?? 32
        let saveSetting = (RemoteFlags.shared.forced[saveButtonFlag]
            ?? RemoteFlags.launchOverrides[saveButtonFlag]) as? NSNumber
        let includesSaveSlot = saveSetting?.boolValue != false
        let estimatedRight = playRight + controlSpacing * (includesSaveSlot ? 2 : 1)
        let nativeRect = controlFrame(nativeOutputButton(in: bar), in: bar)
        let nativeSlot = nativeRect.flatMap { rect -> CGRect? in
            let right = bounds.maxX - rect.midX
            return abs(right - estimatedRight) <= iconSize / 2 ? rect : nil
        }
        // Set the slot before revealing the bar and keep it when Connect finishes laying out.
        let iconRight = nativeSlot.map { bounds.maxX - $0.midX } ?? estimatedRight
        let centerY = (nativeSlot ?? playRect).map { $0.midY - bounds.midY } ?? 0
        let titleLabel = bar.eeveeFirst(UILabel.self) { label in
            let rect = label.convert(label.bounds, to: bar)
            return label.text == track.title && !rect.isEmpty && bounds.intersects(rect)
                && rect.minX >= bounds.minX + 35 && rect.minX <= bounds.minX + 100
        }
        let left = titleLabel.map { $0.convert($0.bounds, to: bar).minX - bounds.minX }
            ?? min(max(playRight + 28, 56), 72)
        guard bounds.width - iconRight - left >= 50 else { return }

        let renderer = MiniPlayerStableOutput(
            host: bar, titleLabel: titleLabel, textLeft: left,
            iconRight: iconRight, iconCenterY: centerY
        )
        presentation = renderer
        renderer.renderTrack(track)
        renderer.renderPort(port)
        let anchor = nativeSlot != nil ? "connect" : playRect != nil ? "play" : "bar"
        writeDebugLog("[MiniPlayerStartup] stable_output_installed anchor=\(anchor) save_slot=\(includesSaveSlot) right=\(Int(iconRight.rounded()))")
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

    static func nativeControlDidMove(_ view: UIView) {
        guard let presentation, presentation.renderedPort != nil, let bar = presentation.bar,
              view.isDescendant(of: bar), isNativeControl(view) else { return }
        presentation.mask(view)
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
        if remotePlayback { stop() }
    }

    private static func stop() {
        let previous = presentation
        presentation = nil
        previous?.restoreNativeViews()
    }

    private init(host: UIView, titleLabel: UILabel?,
                 textLeft: CGFloat, iconRight: CGFloat, iconCenterY: CGFloat) {
        bar = host
        iconFont = Self.iconFont(size: 24)
        titleColor = titleLabel?.textColor ?? .white
        artistColor = titleColor.withAlphaComponent(0.70)
        let textFont = titleLabel?.font ?? UIFont(name: "SpotifyMixUI-Regular", size: 14) ?? .systemFont(ofSize: 14)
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
        let labels = UIStackView(arrangedSubviews: [title, caption])
        labels.axis = .vertical
        labels.spacing = 1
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
        guard renderedTrack != track else { return }
        renderedTrack = track
        let text = NSMutableAttributedString(string: track.title, attributes: [.foregroundColor: titleColor])
        if !track.artist.isEmpty {
            text.append(NSAttributedString(string: " • " + track.artist, attributes: [.foregroundColor: artistColor]))
        }
        title.attributedText = text
    }

    private func renderPort(_ port: Port?) {
        guard renderedPort != port else { return }
        renderedPort = port
        UIView.performWithoutAnimation {
            outputName.text = port?.name
            caption.isHidden = port == nil
            outputIcon.isHidden = port == nil || Self.hideConnectButton
            guard let port else {
                restoreMasks(where: Self.isNativeControl)
                bar?.setNeedsLayout()
                refreshPresentation()
                writeDebugLog("[MiniPlayerStartup] stable_output_local")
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
        if renderedPort == nil, nativeTrackLabelsAreReady() {
            Self.stop()
            writeDebugLog("[MiniPlayerStartup] stable_output_local_handoff")
        } else {
            maskNativeViews()
        }
    }

    private func nativeTrackLabelsAreReady() -> Bool {
        guard let bar, bar.window != nil, let track = renderedTrack else { return false }

        func label(for text: String) -> UILabel? {
            bar.eeveeFirst(UILabel.self) { label in
                guard !label.isDescendant(of: overlay), label.text == text else { return false }
                let frame = label.convert(label.bounds, to: bar)
                guard !frame.isEmpty, frame.intersects(bar.bounds) else { return false }

                // Ignore our temporary layer masks when checking the native layout.
                var ancestor: UIView? = label
                while let view = ancestor, view !== bar {
                    guard !view.isHidden, view.alpha > 0.01 else { return false }
                    ancestor = view.superview
                }
                return ancestor === bar
            }
        }

        guard let nativeTitle = label(for: track.title) else { return false }
        guard !track.artist.isEmpty else { return true }
        guard let nativeArtist = label(for: track.artist), nativeArtist !== nativeTitle else { return false }
        return nativeArtist.convert(nativeArtist.bounds, to: bar).midY
            > nativeTitle.convert(nativeTitle.bounds, to: bar).midY
    }

    private func maskNativeViews() {
        guard let bar else { return }
        maskedViews.removeAll { $0.view == nil }
        for view in bar.subviews where view !== overlay {
            maskNativeControls(in: view)
        }
        if overlay.superview === bar, bar.subviews.last !== overlay {
            bar.bringSubviewToFront(overlay)
        }
    }

    private func maskNativeControls(in view: UIView) {
        if Self.isNativeControl(view) {
            if renderedPort != nil { mask(view) }
            return
        }
        if let controller = view.next as? UIViewController, controller.viewIfLoaded === view,
           Self.classIs(controller, Self.informationClass) || Self.classIs(controller, Self.connectInformationClass) {
            mask(view)
            return
        }
        if let label = view as? UILabel, let track = renderedTrack, let text = label.text,
           let bar, let titleRegion = title.superview {
            let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: bar)
            let region = titleRegion.convert(titleRegion.bounds, to: bar).insetBy(dx: -4, dy: -8)
            if region.contains(center), text == track.title || text == track.artist || text == renderedPort?.name
                || text.hasPrefix(track.title + " • ") || text.hasPrefix(track.title + " · ") {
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

private enum MiniPlayerDevicePickerTrace {
    private static let startedAt = ProcessInfo.processInfo.systemUptime
    private static let registration = Selector(("_setClosuresWithTransferPlayback:pullPlaybackToThisDevice:presentDevicePicker:dismissDevicePicker:"))
    private static let presentation = Selector(("presentDevicePickerWithInteractionIdentifier:completion:"))
    private static let dispatcher = Selector(("_setLatestLinkDispatcher:"))

    private typealias Register = @convention(c) (UnsafeRawPointer, Selector, UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?) -> Void
    private typealias Present = @convention(c) (UnsafeRawPointer, Selector, UnsafeRawPointer?, UnsafeRawPointer?) -> Void
    private typealias SetDispatcher = @convention(c) (UnsafeRawPointer, Selector, UnsafeRawPointer?) -> Void
    private static var pickerOffset: Int?

    static func activate() {
        _ = startedAt
        let name = "_TtC35Connect_DevicePickerIntegrationImpl20CommonActionsManager"
        guard let cls = NSClassFromString(name) else {
            writeDebugLog("[MiniPlayerDevicePicker] hooks_unavailable class=missing")
            return
        }
        guard let registerMethod = checkedMethod(registration, in: cls, encoding: "v48@0:8@?16@?24@?32@?40"),
              let presentMethod = checkedMethod(presentation, in: cls, encoding: "v32@0:8@16@?24"),
              let dispatcherMethod = checkedMethod(dispatcher, in: cls, encoding: "v24@0:8@16") else { return }

        // Spotify 9.2.0 reads the first word of its optional Swift closure at offset 48.
        if let field = class_getInstanceVariable(cls, "presentDevicePicker"),
           ivar_getOffset(field) == 48, class_getInstanceSize(cls) >= 64 {
            pickerOffset = 48
        }

        // This Swift class has Objective-C entry points but does not inherit NSObject.
        // Forward the receiver and opaque arguments without bridging or retaining them.
        let originalRegister = unsafeBitCast(method_getImplementation(registerMethod), to: Register.self)
        let register: @convention(block) (UnsafeRawPointer, UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?) -> Void = {
            receiver, transfer, pull, present, dismiss in
            record("register_begin has_picker_argument=\(present != nil)", manager: receiver, includeCaller: true)
            originalRegister(receiver, registration, transfer, pull, present, dismiss)
            record("register_return", manager: receiver)
        }
        let originalPresent = unsafeBitCast(method_getImplementation(presentMethod), to: Present.self)
        let present: @convention(block) (UnsafeRawPointer, UnsafeRawPointer?, UnsafeRawPointer?) -> Void = {
            receiver, interaction, completion in
            record("picker_request", manager: receiver)
            originalPresent(receiver, presentation, interaction, completion)
        }
        let originalDispatcher = unsafeBitCast(method_getImplementation(dispatcherMethod), to: SetDispatcher.self)
        let setDispatcher: @convention(block) (UnsafeRawPointer, UnsafeRawPointer?) -> Void = { receiver, linkDispatcher in
            originalDispatcher(receiver, dispatcher, linkDispatcher)
            record("dispatcher_updated available=\(linkDispatcher != nil)", manager: receiver, includeCaller: true)
        }

        method_setImplementation(registerMethod, imp_implementationWithBlock(register))
        method_setImplementation(presentMethod, imp_implementationWithBlock(present))
        method_setImplementation(dispatcherMethod, imp_implementationWithBlock(setDispatcher))
        writeDebugLog("[MiniPlayerDevicePicker] hooks_installed picker_offset_verified=\(pickerOffset != nil)")
    }

    private static func checkedMethod(_ selector: Selector, in cls: AnyClass, encoding: String) -> Method? {
        let method = class_getInstanceMethod(cls, selector)
        let actual = method.flatMap { method_getTypeEncoding($0) }.map { String(cString: $0) } ?? "missing"
        guard actual == encoding, class_getSuperclass(cls).flatMap({ class_getInstanceMethod($0, selector) }) != method else {
            writeDebugLog("[MiniPlayerDevicePicker] hooks_unavailable selector=\(NSStringFromSelector(selector)) encoding=\(actual)")
            return nil
        }
        return method
    }

    private static func callerOffsets() -> String {
        guard let executable = Bundle.main.executableURL?.lastPathComponent else { return "unknown" }
        let offsets = Thread.callStackReturnAddresses.compactMap { number -> String? in
            guard let address = UnsafeRawPointer(bitPattern: number.uintValue) else { return nil }
            var info = Dl_info()
            guard dladdr(address, &info) != 0, let path = info.dli_fname, let base = info.dli_fbase,
                  String(cString: path).split(separator: "/").last == executable[...] else { return nil }
            return String(UInt(bitPattern: address) - UInt(bitPattern: base), radix: 16)
        }
        return offsets.prefix(12).joined(separator: ",")
    }

    private static func record(_ event: String, manager: UnsafeRawPointer, includeCaller: Bool = false) {
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        guard elapsed < 25, UserDefaults.debugLoggingEnabled else { return }
        let state = pickerOffset.map { manager.load(fromByteOffset: $0, as: UInt.self) == 0 ? "missing" : "registered" } ?? "unknown"
        let details = "\(event) manager=\(UInt(bitPattern: manager).hashValue) picker=\(state)"
        let caller = includeCaller ? " spotify_callers=\(callerOffsets())" : ""
        writeDebugLog("[MiniPlayerDevicePicker] +\(Int(elapsed * 1000))ms \(details)\(caller)")
    }
}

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
        orig.aggregator(aggregator, didUpdateActiveConnectEntity: entity)
        if Thread.isMainThread {
            MiniPlayerStartupTrace.logConnect("connect_entity_callback entity_available=\(entity != nil)")
            MiniPlayerStableOutput.activeEntityDidChange(entity)
        } else {
            DispatchQueue.main.async {
                MiniPlayerStartupTrace.logConnect("connect_entity_callback entity_available=\(entity != nil)")
                MiniPlayerStableOutput.activeEntityDidChange(entity)
            }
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
        MiniPlayerStartupResume.observeBar(target, view: view)
        MiniPlayerStableOutput.barDidLayOut(view)
    }

    func viewDidAppear(_ animated: Bool) {
        orig.viewDidAppear(animated)
        if let view = target.viewIfLoaded {
            MiniPlayerStartupResume.observeBar(target, view: view)
        }
    }
}
