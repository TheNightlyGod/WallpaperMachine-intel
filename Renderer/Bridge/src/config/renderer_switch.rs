//! The app's side of each process-wide renderer switch: where the config
//! keeps its value and how the startup log names it. The names and defaults
//! in the config file are the config's own; nothing here changes them.

use wallpaper_core::RendererSwitch;

use super::AppConfig;

/// Where a [`RendererSwitch`] is saved, and how the startup log names it.
pub(crate) trait RendererSwitchConfig {
    /// How the startup log names the switch.
    fn label(self) -> &'static str;
    /// The switch's saved value.
    fn saved(self, config: &AppConfig) -> bool;
    /// Where the switch's value is saved.
    fn slot(self, config: &mut AppConfig) -> &mut bool;
}

impl RendererSwitchConfig for RendererSwitch {
    fn label(self) -> &'static str {
        match self {
            Self::SceneOptimization => "scene optimization",
            Self::SceneOnDemand => "on-demand rendering",
            Self::VideoPlaneSampling => "video-plane sampling",
            Self::DisplayFraming => "SDR display framing",
            Self::MetalFxUpscaling => "MetalFX upscaling",
        }
    }

    fn saved(self, config: &AppConfig) -> bool {
        match self {
            Self::SceneOptimization => config.quality.scene_optimization_enabled,
            Self::SceneOnDemand => config.quality.scene_on_demand_enabled,
            Self::VideoPlaneSampling => config.experimental.scene_video_plane_sampling,
            Self::DisplayFraming => config.experimental.scene_display_framing,
            Self::MetalFxUpscaling => config.quality.metalfx_upscaling_enabled,
        }
    }

    fn slot(self, config: &mut AppConfig) -> &mut bool {
        match self {
            Self::SceneOptimization => &mut config.quality.scene_optimization_enabled,
            Self::SceneOnDemand => &mut config.quality.scene_on_demand_enabled,
            Self::VideoPlaneSampling => &mut config.experimental.scene_video_plane_sampling,
            Self::DisplayFraming => &mut config.experimental.scene_display_framing,
            Self::MetalFxUpscaling => &mut config.quality.metalfx_upscaling_enabled,
        }
    }
}
