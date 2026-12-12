//! What plays on top of a saved value: the frame-rate ceiling in force, the
//! host's transient mute and its transient gain.

use wallpaper_core::project::SceneDesc;

use super::AudioGain;

/// The transient state every playback host applies on top of what was saved.
///
/// None of it is saved and all of it is applied live, so the rate, mute and
/// volume a live change sends, the ones a reconcile opens a scene with and the
/// ones an unchanged check compares against all come from here. The engine
/// reopens a scene whose descriptor differs from the one it runs.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LiveOverlay {
    /// The frame-rate ceiling in force; `None` means no limit.
    pub fps_cap: Option<u32>,
    /// Mutes every wallpaper on top of its saved mute.
    pub audio_suppressed: bool,
    /// Scales every wallpaper's saved volume.
    pub audio_gain: AudioGain,
}

impl LiveOverlay {
    /// The saved rate, never above the ceiling and never 0.
    #[must_use]
    pub fn fps(self, saved: u32) -> u32 {
        self.fps_cap.map_or(saved, |cap| saved.min(cap)).max(1)
    }

    /// The saved mute with the transient mute on top.
    #[must_use]
    pub fn muted(self, saved: bool) -> bool {
        saved || self.audio_suppressed
    }

    /// The saved volume under the transient gain: a scene's validated volume,
    /// or the plain level a web page or a native video is handed.
    #[must_use]
    pub fn volume<V: Copy + Into<f32> + TryFrom<f32>>(self, saved: V) -> V {
        // Two numbers from 0 to 1 multiply to one, so the fallback is never taken.
        V::try_from(self.audio_gain.applied_to(saved.into())).unwrap_or(saved)
    }

    /// `scene` as its renderer runs it: the saved rate under the ceiling,
    /// the saved mute with the transient mute on top, and the saved volume
    /// under the transient gain.
    ///
    /// All three are applied live, and applying them rewrites the open scene's
    /// descriptor. So every reconcile hands over, and every unchanged check
    /// compares against, this form: the saved values would reload each capped,
    /// muted or turned-down scene on every Apply, display edit, backend switch
    /// or repair.
    #[must_use]
    pub fn scene(self, mut scene: SceneDesc) -> SceneDesc {
        scene.fps = self.fps(scene.fps);
        scene.audio_muted = self.muted(scene.audio_muted);
        scene.audio_volume = self.volume(scene.audio_volume);
        scene
    }
}

#[cfg(test)]
mod tests {
    use wallpaper_core::{DisplayDesc, media::audio::AudioVolume};

    use super::*;

    fn overlay(fps_cap: Option<u32>, audio_suppressed: bool, gain: f32) -> LiveOverlay {
        LiveOverlay {
            fps_cap,
            audio_suppressed,
            audio_gain: AudioGain::new(gain).expect("a gain from 0 to 1"),
        }
    }

    #[test]
    fn the_rate_stays_under_the_ceiling_and_never_reaches_zero() {
        for (cap, saved, plays) in [
            (None, 30, 30),
            (Some(60), 30, 30),
            (Some(24), 30, 24),
            (Some(0), 30, 1),
            // No saved rate is 0: every one passes through `resolve_frame_rate`.
            (None, 0, 1),
        ] {
            assert_eq!(
                overlay(cap, false, 1.0).fps(saved),
                plays,
                "{saved} under {cap:?}"
            );
        }
    }

    #[test]
    fn the_transient_mute_only_adds_to_the_saved_one() {
        for (saved, suppressed, plays) in [
            (false, false, false),
            (true, false, true),
            (false, true, true),
            (true, true, true),
        ] {
            assert_eq!(overlay(None, suppressed, 1.0).muted(saved), plays);
        }
    }

    #[test]
    fn the_gain_scales_a_plain_level_and_a_scene_volume_alike() {
        for (gain, saved, plays) in [(1.0, 0.75, 0.75), (0.5, 0.75, 0.375), (0.0, 0.75, 0.0)] {
            let overlay = overlay(None, false, gain);
            let volume = AudioVolume::try_from(saved).expect("a volume from 0 to 1");
            assert_eq!(overlay.volume(saved), plays, "{saved} at gain {gain}");
            assert_eq!(
                f32::from(overlay.volume(volume)),
                plays,
                "{saved} at gain {gain}"
            );
        }
    }

    #[test]
    fn a_scene_runs_its_saved_rate_mute_and_volume_under_the_overlay() {
        let mut saved = SceneDesc::builder(
            DisplayDesc::new(1, 0, 0, 1920, 1080, 2.0),
            "/a/project.json",
        )
        .build()
        .expect("a valid scene descriptor");
        saved.fps = 30;
        saved.audio_volume = AudioVolume::try_from(0.75).expect("a volume from 0 to 1");

        let live = overlay(Some(24), true, 0.5).scene(saved.clone());

        assert_eq!(
            (live.fps, live.audio_muted, f32::from(live.audio_volume)),
            (24, true, 0.375)
        );
        let mut restored = live;
        (restored.fps, restored.audio_muted, restored.audio_volume) =
            (30, false, saved.audio_volume);
        assert_eq!(restored, saved, "nothing else changes");
    }
}
