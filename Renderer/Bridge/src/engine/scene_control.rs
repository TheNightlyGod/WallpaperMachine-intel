//! One live change to one open scene, the argument of `EngineFacade::control_scene`.

use wallpaper_core::{
    media::{MediaPollResult, audio::AudioVolume},
    project::{ScalingMode, SceneFraming},
};

/// One live change to one open scene, applied while the scene runs and
/// without rebuilding it.
///
/// Each variant carries the arguments of the `EngineFacade` setter of the same
/// name, whose documentation describes the change. The names that differ:
/// `Media` is `update_media`, `MediaEvent` is `submit_media_event_json`,
/// `MediaArtwork` is `apply_system_media_artwork`, and `AudioCapture` is
/// `set_audio_capture_enabled`.
#[derive(Clone, Debug)]
pub enum SceneControl {
    Media {
        enabled: bool,
        state: MediaPollResult,
    },
    Volume(AudioVolume),
    Muted(bool),
    AudioResponse(bool),
    MediaIntegration(bool),
    MediaEvent(String),
    MediaArtwork {
        width: u32,
        height: u32,
        rgba: Vec<u8>,
    },
    AudioCapture(bool),
    ScalingMode(ScalingMode),
    ScalingFactor(f64),
    Framing(SceneFraming),
    PreviewFraming(SceneFraming),
    Fps(u32),
    RenderScale(f32),
    MousePosition {
        x: f64,
        y: f64,
    },
    MouseButton {
        button: u32,
        pressed: bool,
    },
    MouseEntered(bool),
}
