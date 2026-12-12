//! The renderer's process-wide switches.

/// One of the renderer's process-wide switches: a single on/off value the
/// renderer keeps for every scene, each set through its own C function.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RendererSwitch {
    /// Scene render optimisation, for the renderer process.
    ///
    /// On by default. It reuses the previous frame's pixels for render targets
    /// whose inputs have not changed and removes copy passes proven redundant;
    /// it does not change resolution, frame rate or animation timing.
    SceneOptimization,
    /// Whole-scene on-demand updating, for every scene.
    ///
    /// A scene that can be shown to have nothing advancing on its own stops
    /// its frame clock entirely and waits for an event. This is not a frame
    /// rate setting: a scene that cannot be shown to be still keeps its
    /// existing cadence, at full quality.
    SceneOnDemand,
    /// Direct NV12 plane sampling inside native Metal scenes.
    ///
    /// Off by default. A material whose shader could be translated to sample
    /// the decoder's planes then does so and produces no full-frame colour
    /// conversion. It is a selection between two programs that were both
    /// compiled with the scene's graph, never a reason to change backend.
    VideoPlaneSampling,
    /// SDR display framing inside native Metal scenes.
    ///
    /// Off by default. An SDR scene at Display resolution whose canvas
    /// overhangs the display (Fill, or original size, crops it) then draws
    /// only the part the display shows instead of the whole layout cropped.
    /// It is not byte-identical to drawing the whole layout. A running scene
    /// takes the change at its next frame, sizing its targets again in place;
    /// nothing is rebuilt. `WALLPAPER_MACHINE_SDR_FRAMING` overrides it.
    DisplayFraming,
    /// Bringing a scene drawn below full resolution back to full size with
    /// MetalFX instead of a bilinear stretch, for every scene.
    ///
    /// Off by default. Nothing changes at render scale 1. A scene picks it up
    /// at its next presented frame; nothing is rebuilt.
    MetalFxUpscaling,
}

impl RendererSwitch {
    /// Every switch, in the order a host pushes them before the first scene
    /// opens.
    pub const ALL: [Self; 5] = [
        Self::SceneOptimization,
        Self::SceneOnDemand,
        Self::VideoPlaneSampling,
        Self::DisplayFraming,
        Self::MetalFxUpscaling,
    ];
}

#[cfg(test)]
mod tests {
    use super::RendererSwitch;
    use crate::owe::{backend::OweBackend, sys};

    /// What the renderer holds for `switch`, read back through its own C getter.
    fn held(switch: RendererSwitch) -> bool {
        // SAFETY: each getter takes nothing and loads one process-wide flag.
        unsafe {
            match switch {
                RendererSwitch::SceneOptimization => sys::owe_scene_optimization_enabled(),
                RendererSwitch::SceneOnDemand => sys::owe_scene_on_demand_enabled(),
                RendererSwitch::VideoPlaneSampling => sys::owe_scene_video_plane_sampling_enabled(),
                RendererSwitch::DisplayFraming => sys::owe_scene_display_framing_enabled(),
                RendererSwitch::MetalFxUpscaling => sys::owe_metalfx_upscaling_enabled(),
            }
        }
    }

    #[test]
    fn each_switch_sets_its_own_renderer_flag_and_no_other() {
        let backend = OweBackend::initialize().unwrap();
        let before = RendererSwitch::ALL.map(held);
        for switch in RendererSwitch::ALL {
            backend.set_renderer_switch(switch, !held(switch)).unwrap();
            let changed: Vec<RendererSwitch> = RendererSwitch::ALL
                .into_iter()
                .zip(before)
                .filter(|&(other, was)| held(other) != was)
                .map(|(other, _)| other)
                .collect();
            backend.set_renderer_switch(switch, !held(switch)).unwrap();
            assert_eq!(changed, [switch], "only {switch:?}'s own flag changes");
        }
        assert_eq!(
            RendererSwitch::ALL.map(held),
            before,
            "every flag is back as it was"
        );
    }
}
