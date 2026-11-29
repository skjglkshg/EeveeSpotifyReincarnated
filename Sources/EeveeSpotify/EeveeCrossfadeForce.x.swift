import Foundation
import Orion

// The fade engine reads crossfade-enable from the persisted prefs; the duration
// slider writes setAudioCrossfadeTime: but never flips audioCrossfade, so it
// stays disabled (gapless). Keep the enable bool in sync with the duration.

struct EeveeCrossfadePrefGroup: HookGroup {}

class PreferencesCrossfadeHook: ClassHook<NSObject> {
    typealias Group = EeveeCrossfadePrefGroup
    static let targetName = "_TtC31Preferences_CorePreferencesImpl28SPTPreferencesImplementation"

    func setAudioCrossfadeTime(_ value: Int) {
        orig.setAudioCrossfadeTime(value)
        orig.setAudioCrossfade(value > 0)
    }

    // Passthrough; declared so orig.setAudioCrossfade is callable above.
    func setAudioCrossfade(_ value: Bool) {
        orig.setAudioCrossfade(value)
    }
}

enum EeveeCrossfade {
    // forced in 9.2's remote configuration (rewriteRemoteConfigurationData), where a Spotify experiment now
    // turns crossfade off: the settings row, the core's own gate, and both sides reading crossfade from the
    // local prefs the hook above keeps in step, rather than the server's playback settings.
    static let replacements = [
        EeveePropertyReplacement(name: "crossfade_enabled", scope: "ios-feature-settings", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "crossfade_enabled", scope: "core-playback-setup", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "use_playback_settings_crossfade", scope: "ios-feature-settings", modification: .forceBool(false)),
        EeveePropertyReplacement(name: "use_playback_settings_crossfade", scope: "playback-settings", modification: .forceBool(false)),
    ]
}

enum EeveeMusicVideo {
    static let replacements = [
        EeveePropertyReplacement(name: "npv_music_video_enabled", scope: "ios-musicvideos-relatedvideopage-impl", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "enable_music_video_playback", scope: "core-player", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "allow_showing_music_videos_setting", scope: "ios-video-videocontent-settings-impl", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "music_videos_enabled", scope: "ios-feature-freetiertrack", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "enable_music_videos_toggle", scope: "ios-subscriptionmanagement-videosettingspage-impl", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "floating_music_videos_unit_enabled", scope: "ios-feature-nowplaying", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "kub_adap_on_npv_music_videos_enabled", scope: "ios-betamax-sdkintegration", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "larger_npb_video_by_default", scope: "ios-feature-nowplaying-settings", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "larger_npb_video_setting", scope: "ios-feature-nowplaying-settings", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "npb_video_edge_to_edge", scope: "ios-feature-nowplayingbar", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "video_in_miniplayer", scope: "ios-feature-nowplaying", modification: .forceBool(true)),
        EeveePropertyReplacement(name: "is_npb_app_root_layout_migration_on_mobile_enabled", scope: "ios-adaptivelayout-experimentationmanager", modification: .forceBool(false)),
    ]
}

func activateEeveeCrossfadeForce() {
    guard NSClassFromString(PreferencesCrossfadeHook.targetName) != nil else {
        eeveeLog("[EeveeSpotify][Crossfade] Skipped: \(PreferencesCrossfadeHook.targetName) not found")
        return
    }
    EeveeCrossfadePrefGroup().activate()
}
