import Orion
import UIKit

struct KaraokeFooterGroup: HookGroup {}

extension Notification.Name {
    static let eeveeKaraokeLyricsChanged = Notification.Name("EeveeKaraokeLyricsChanged")
}

class KaraokeFooterUnitHook: ClassHook<UIViewController> {
    typealias Group = KaraokeFooterGroup
    static let targetName = "_TtC20NowPlaying_ModesImpl18FooterElementsUnit"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard #available(iOS 15.0, *), let root = target.viewIfLoaded else { return }
        KaraokeFooterButton.meter.measure { KaraokeFooterButton.attach(to: root) }
    }
}

@available(iOS 15.0, *)
enum KaraokeFooterButton {
    static let meter = PerfMeter("Karaoke][FooterButton")

    private static var stateKey: UInt8 = 0

    private static func configuration() -> UIButton.Configuration {
        var config: UIButton.Configuration
        if #available(iOS 26.0, *), KaraokeGlass.isEnabled {
            config = .glass()
        } else {
            config = .plain()
            config.background.backgroundColor = UIColor(white: 1, alpha: 0.15)
        }
        config.title = "karaoke_word_synced_button".localized
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 13, weight: .semibold)
            return attributes
        }
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
        return config
    }

    // Spotify may keep two footer controllers alive during a transition.
    // Each root owns its button, so a late layout cannot steal it from the visible player.
    private final class Footer {
        weak var row: UIStackView?
        weak var window: UIWindow?
        let button = UIButton(configuration: KaraokeFooterButton.configuration())
        private var observers: [NSObjectProtocol] = []

        init() {
            button.overrideUserInterfaceStyle = .dark
            button.addAction(UIAction { _ in KaraokeOverlayPresenter.present() }, for: .primaryActionTriggered)
            for name in [Notification.Name.eeveeKaraokeLyricsChanged, UIApplication.didBecomeActiveNotification] {
                observers.append(NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] _ in
                    guard let self, self.button.window != nil else { return }
                    self.update(refresh: true)
                })
            }
        }

        deinit {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }

        func update(refresh: Bool) {
            let hidden = !KaraokeOverlayPresenter.isAvailableForCurrentTrack()
            let becameVisible = button.isHidden && !hidden
            if button.isHidden != hidden { button.isHidden = hidden }
            if !hidden, KaraokeGlass.isEnabled, refresh || becameVisible || button.configuration == nil {
                UIView.performWithoutAnimation {
                    button.configuration = KaraokeFooterButton.configuration()
                    button.setNeedsUpdateConfiguration()
                }
            }
        }
    }

    static func attach(to root: UIView) {
        let footer: Footer
        if let existing = objc_getAssociatedObject(root, &stateKey) as? Footer {
            footer = existing
        } else {
            footer = Footer()
            objc_setAssociatedObject(root, &stateKey, footer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        let changedRow = footer.row?.isDescendant(of: root) != true
        if changedRow {
            footer.row = root.eeveeFirst(UIStackView.self, where: {
                !$0.isDescendant(of: footer.button) && $0.arrangedSubviews.count >= 2
            })
        }
        guard let row = footer.row else { footer.button.isHidden = true; return }
        let button = footer.button
        let refresh = changedRow || footer.window !== root.window || button.superview !== root
        footer.window = root.window
        if button.superview !== root { root.addSubview(button) }
        else if root.subviews.last !== button { root.bringSubviewToFront(button) }
        footer.update(refresh: refresh)
        let rowFrame = row.convert(row.bounds, to: root)
        let size = button.intrinsicContentSize
        let frame = CGRect(x: root.bounds.midX - size.width / 2, y: rowFrame.midY - size.height / 2, width: size.width, height: size.height)
        if button.frame != frame { button.frame = frame }
    }
}

func activateKaraokeFooterButton() {
    guard #available(iOS 15.0, *), UserDefaults.lyricsSource.supportsCustomLyricsView else { return }
    let start = CFAbsoluteTimeGetCurrent()
    guard NSClassFromString(KaraokeFooterUnitHook.targetName) != nil else {
        eeveeLog("[EeveeSpotify][Karaoke] Footer button skipped: footer unit missing")
        return
    }
    KaraokeFooterGroup().activate()
    eeveeLog("[EeveeSpotify][Karaoke] Footer button active (%.2f ms)", (CFAbsoluteTimeGetCurrent() - start) * 1000)
}
