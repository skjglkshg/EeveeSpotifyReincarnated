import AVFoundation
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
        MiniPlayerStartupAudioRoute.activate()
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

    fileprivate static var withinLaunchWindow: Bool {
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
        MiniPlayerStartupAudioRoute.barDidLayOut()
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
            MiniPlayerStartupOutputSwitcher.prepare(in: bar)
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
        if canResume { MiniPlayerStartupOutputSwitcher.retry(in: bar) }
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
    private weak var bar: UIView?
    private weak var gradient: UIView?
    private var lastBackdrop: String?
    private var lastRoute: String?
    private let startedAt = ProcessInfo.processInfo.systemUptime

    static func start(on bar: UIView) {
        guard UserDefaults.debugLoggingEnabled else { return }
        let trace = MiniPlayerStartupTrace(bar: bar)
        DispatchQueue.main.async { trace.sample() }
    }

    private init(bar: UIView) { self.bar = bar }

    private func sample() {
        guard let bar, UserDefaults.debugLoggingEnabled else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        guard elapsed < 10 else { return }
        if let window = bar.window {
            let stamp = Int(elapsed * 1000)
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
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { self.sample() }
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

private enum MiniPlayerStartupOutputSwitcher {
    private static let holderClass = NSClassFromString("_TtC23Connect_EntryPointsImpl37ConnectButtonOutputSwitcherViewHolder")
    private static let modelClass = NSClassFromString("_TtC23Connect_EntryPointsImpl40ConnectButtonOutputSwitcherViewModelImpl")
    private static let updateSelector = Selector((
        "modelDidUpdateConnectToDisconnectedStateWithAudioOutputDeviceName:audioOutputDeviceType:audioOutputConnectionType:"
    ))
    private static var retryUntil: TimeInterval = 0
    private static var nextAttempt: TimeInterval = 0

    static func prepare(in bar: UIView) {
        retryUntil = ProcessInfo.processInfo.systemUptime + 0.75
        retry(in: bar)
    }

    static func retry(in bar: UIView) {
        let now = ProcessInfo.processInfo.systemUptime
        guard retryUntil > 0, now >= nextAttempt else { return }
        guard now < retryUntil else {
            retryUntil = 0
            writeDebugLog("[MiniPlayerStartup] native_startup_output_switcher_unavailable")
            return
        }
        nextAttempt = now + 0.08

        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let output = outputs.first(where: { presentation(for: $0.portType) != nil }),
              let presentation = presentation(for: output.portType), !output.portName.isEmpty else {
            retryUntil = 0
            return
        }
        guard let holderClass, let modelClass else { return }
        let holder = bar.eeveeFirst(UIView.self) {
            ObjectIdentifier(type(of: $0)) == ObjectIdentifier(holderClass)
        }
        guard let holder, let model = viewModel(of: holder, holderClass: holderClass),
              ObjectIdentifier(type(of: model)) == ObjectIdentifier(modelClass) else { return }

        // A single initial update allows the regular Connect callbacks to take over immediately.
        retryUntil = 0
        guard isWaitingForOutput(model, modelClass: modelClass),
              let method = class_getInstanceMethod(modelClass, updateSelector),
              let encoding = method_getTypeEncoding(method), String(cString: encoding) == "v40@0:8@16Q24Q32" else { return }
        typealias Update = @convention(c) (NSObject, Selector, NSString, UInt, UInt) -> Void
        let update = unsafeBitCast(method_getImplementation(method), to: Update.self)
        UIView.performWithoutAnimation {
            update(model, updateSelector, output.portName as NSString, presentation.device, presentation.connection)
        }
        writeDebugLog("[MiniPlayerStartup] native_startup_output_shown port=\(output.portType.rawValue)")
    }

    private static func presentation(for port: AVAudioSession.Port) -> (device: UInt, connection: UInt)? {
        // These are the output switcher's presentation values on Spotify build 920002054.
        switch port {
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return (0, 2)
        case .airPlay: return (4, 3)
        case .carAudio: return (12, 4)
        default: return nil
        }
    }

    private static func viewModel(of holder: UIView, holderClass: AnyClass) -> NSObject? {
        // The verified holder has a class-bound Swift protocol field; its first word is the object.
        guard let field = class_getInstanceVariable(holderClass, "viewModel") else { return nil }
        let offset = ivar_getOffset(field)
        guard offset >= MemoryLayout<UInt>.size,
              offset + 2 * MemoryLayout<UInt>.size <= class_getInstanceSize(holderClass) else { return nil }
        return withExtendedLifetime(holder) {
            let bytes = UnsafeRawPointer(Unmanaged.passUnretained(holder).toOpaque())
            return bytes.load(fromByteOffset: offset, as: Optional<Unmanaged<NSObject>>.self)?.takeUnretainedValue()
        }
    }

    private static func isWaitingForOutput(_ model: NSObject, modelClass: AnyClass) -> Bool {
        // Only seed the unnamed local state. Connected and connecting states have different tags.
        guard let field = class_getInstanceVariable(modelClass, "connectionState") else { return false }
        let offset = ivar_getOffset(field)
        guard offset == 80, class_getInstanceSize(modelClass) > offset + 40 else { return false }
        let bytes = UnsafeRawPointer(Unmanaged.passUnretained(model).toOpaque()).advanced(by: offset)
        let stateTag = bytes.load(fromByteOffset: 40, as: UInt8.self)
        return stateTag & 0xc0 == 0x40
            && bytes.load(as: UInt64.self) == 0
            && bytes.load(fromByteOffset: 8, as: UInt64.self) == 0
    }
}

private enum MiniPlayerStartupAudioRoute {
    private static let eventSourceClass = NSClassFromString("_TtC22Connect_AggregatorImpl25WirelessRouterEventSource")
    private static let refreshSelector = Selector(("pullWirelessRoutesAvailability"))
    private static let activeNameSelector = Selector(("activeDeviceName"))
    private static let changedSelector = Selector(("wirelessActiveDeviceDidChange"))
    private static weak var manager: NSObject?
    private static weak var eventSource: NSObject?
    private static var barLaidOut = false
    private static var requestedRefresh = false
    private static var deliveredCurrentRoute = false

    static func activate() {
        guard eventSourceClass != nil, NSClassFromString(MiniPlayerWirelessRoutesHook.targetName) != nil else { return }
        MiniPlayerWirelessRoutesGroup().activate()
    }

    static func observe(_ source: NSObject, manager routes: NSObject) {
        guard MiniPlayerStartupResume.withinLaunchWindow, let eventSourceClass,
              source.isKind(of: eventSourceClass) else { return }
        // Give Spotify time to finish registering the source with its event consumers.
        DispatchQueue.main.async { [weak source, weak routes] in
            guard let source, let routes else { return }
            if manager !== routes || eventSource !== source {
                requestedRefresh = false
                deliveredCurrentRoute = false
            }
            manager = routes
            eventSource = source
            refresh()
        }
    }

    static func barDidLayOut() {
        barLaidOut = true
        refresh()
    }

    private static func refresh() {
        guard MiniPlayerStartupResume.withinLaunchWindow,
              UIApplication.shared.applicationState != .background,
              let manager, let eventSource else { return }
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard !outputs.isEmpty else { return }

        if !requestedRefresh, manager.responds(to: refreshSelector) {
            requestedRefresh = true
            // Let Spotify determine whether the current output should appear in the bar.
            _ = manager.perform(refreshSelector)
            writeDebugLog("[MiniPlayerStartup] native_wireless_route_refresh")
        }

        guard barLaidOut, !deliveredCurrentRoute, manager.responds(to: activeNameSelector),
              let activeName = manager.perform(activeNameSelector)?.takeUnretainedValue() as? String,
              !activeName.isEmpty, outputs.contains(where: {
                  $0.portName.caseInsensitiveCompare(activeName) == .orderedSame
              }), eventSource.responds(to: changedSelector) else { return }
        // An unchanged Spotify route can skip notifying recently registered consumers.
        deliveredCurrentRoute = true
        _ = eventSource.perform(changedSelector)
        writeDebugLog("[MiniPlayerStartup] native_wireless_route_republished")
    }
}

struct MiniPlayerWirelessRoutesGroup: HookGroup {}

class MiniPlayerWirelessRoutesHook: ClassHook<NSObject> {
    typealias Group = MiniPlayerWirelessRoutesGroup
    static let targetName = "_TtC31Connect_WirelessRoutesSwiftImpl21WirelessRoutesManager"

    func addObserver(_ observer: NSObject) {
        orig.addObserver(observer)
        MiniPlayerStartupAudioRoute.observe(observer, manager: target)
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
    }

    func viewDidAppear(_ animated: Bool) {
        orig.viewDidAppear(animated)
        if let view = target.viewIfLoaded {
            MiniPlayerStartupResume.observeBar(target, view: view)
        }
    }
}
