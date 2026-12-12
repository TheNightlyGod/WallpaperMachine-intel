//! A live change of volume, mute or frame rate pushes what the next reconcile
//! hands the engine for that scene, under every transient gain, transient mute
//! and frame-rate cap. Were the two to disagree, the engine would reopen the
//! scene on that reconcile.
use futures_util::{FutureExt as _, future::BoxFuture};
use wallpaper_core::{DisplaySnapshotEntry, project::SceneHandle};

use super::{
    engine_release::EngineRelease,
    fixture_values::identified,
    live_scene_fixture::{bridge, installed, live, showing},
};
use crate::{
    WallpaperBridge,
    actor::state::BridgeActorState,
    config::{
        AppConfig, MonitorCfg, MonitorSettingsCfg, QualityCfg, SerializedSelector, WallpaperConfig,
    },
    display::DisplaySnapshotExt,
    engine::{AudioGain, FakeEngineFacade},
};

const SCENIC: &str = "scenic";
/// The handles the fake shows the main and the mirror scene behind.
const MAIN: u64 = 1;
const MIRROR: u64 = 2;

/// The transient state a live change is made under.
#[derive(Clone, Copy, Debug)]
struct Overlay {
    gain: f32,
    suppressed: bool,
    cap: Option<u32>,
}

impl Overlay {
    const fn new(gain: f32, suppressed: bool, cap: Option<u32>) -> Self {
        Self {
            gain,
            suppressed,
            cap,
        }
    }

    /// The saved volume `saved` as it plays under this overlay.
    fn volume(self, saved: f32) -> Live {
        Live::Volume(saved * self.gain)
    }

    fn muted(self, saved: bool) -> Live {
        Live::Muted(saved || self.suppressed)
    }

    fn fps(self, saved: u32) -> Live {
        Live::Fps(self.cap.map_or(saved, |cap| saved.min(cap)))
    }
}

/// Unity and a lowered gain, suppression off and on, and no frame-rate cap or
/// one below every rate the displays run at (30 saved, or their own 60).
const OVERLAYS: [Overlay; 8] = [
    Overlay::new(1.0, false, None),
    Overlay::new(1.0, false, Some(24)),
    Overlay::new(1.0, true, None),
    Overlay::new(1.0, true, Some(24)),
    Overlay::new(0.5, false, None),
    Overlay::new(0.5, false, Some(24)),
    Overlay::new(0.5, true, None),
    Overlay::new(0.5, true, Some(24)),
];

/// One value sent live to an open scene.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Live {
    Volume(f32),
    Muted(bool),
    Fps(u32),
}

type Pushes = Vec<(SceneHandle, Live)>;

fn on_main(value: Live) -> Pushes {
    vec![(SceneHandle::new(MAIN), value)]
}

fn on_mirror(value: Live) -> Pushes {
    vec![(SceneHandle::new(MIRROR), value)]
}

/// Every live push the fake engine has received: volumes, then mutes, then
/// frame rates, each kind in the order it arrived.
fn received(engine: &FakeEngineFacade) -> [Pushes; 3] {
    [
        tagged(engine.audio_volume_calls(), Live::Volume),
        tagged(engine.audio_muted_calls(), Live::Muted),
        tagged(engine.fps_calls(), Live::Fps),
    ]
}

fn tagged<T>(calls: Vec<(SceneHandle, T)>, live: fn(T) -> Live) -> Pushes {
    calls
        .into_iter()
        .map(|(handle, value)| (handle, live(value)))
        .collect()
}

/// What arrived after `earlier` was read.
fn since(earlier: &[Pushes; 3], now: [Pushes; 3]) -> Pushes {
    now.into_iter()
        .zip(earlier)
        .flat_map(|(mut pushes, seen)| pushes.split_off(seen.len()))
        .collect()
}

/// One live change: the overlay the bridge holds before it, given the one in
/// force after it, the change itself, and what it pushes under that overlay.
struct Case {
    change: &'static str,
    before: fn(Overlay) -> Overlay,
    apply: for<'a> fn(&'a WallpaperBridge, Overlay) -> BoxFuture<'a, ()>,
    pushed: fn(Overlay) -> Pushes,
}

fn unchanged(overlay: Overlay) -> Overlay {
    overlay
}

fn accepted<T, E: std::fmt::Debug>(result: Result<T, E>) {
    result.expect("the bridge accepts the change");
}

/// Volume, mute and frame rate on the independent display and on its mirror,
/// then the host's transient mute and gain and the user's frame-rate cap over
/// both open scenes. The main display's wallpaper is saved at 0.75 and muted,
/// the mirror at 0.5 and not muted, so a change that drops the suppression or
/// the gain shows either way. Neither saves a rate until a change saves 30, so
/// both run at their displays' 60 Hz.
const CASES: [Case; 11] = [
    Case {
        change: "SetVolume",
        before: unchanged,
        apply: |bridge, _| bridge.set_volume(SCENIC.into(), 0.25).map(accepted).boxed(),
        pushed: |overlay| on_main(overlay.volume(0.25)),
    },
    Case {
        change: "SetDisplayVolume",
        before: unchanged,
        apply: |bridge, _| {
            bridge
                .set_display_volume(SCENIC.into(), "primary".into(), 0.25)
                .map(accepted)
                .boxed()
        },
        pushed: |overlay| on_main(overlay.volume(0.25)),
    },
    Case {
        change: "SetMirrorVolume",
        before: unchanged,
        apply: |bridge, _| {
            bridge
                .set_mirror_volume("2".into(), 0.25)
                .map(accepted)
                .boxed()
        },
        pushed: |overlay| on_mirror(overlay.volume(0.25)),
    },
    Case {
        change: "SetMuted",
        before: unchanged,
        apply: |bridge, _| bridge.set_muted(SCENIC.into(), false).map(accepted).boxed(),
        pushed: |overlay| on_main(overlay.muted(false)),
    },
    Case {
        change: "SetDisplayMuted",
        before: unchanged,
        apply: |bridge, _| {
            bridge
                .set_display_muted(SCENIC.into(), "primary".into(), false)
                .map(accepted)
                .boxed()
        },
        pushed: |overlay| on_main(overlay.muted(false)),
    },
    Case {
        change: "SetMirrorMuted",
        before: unchanged,
        apply: |bridge, _| {
            bridge
                .set_mirror_muted("2".into(), false)
                .map(accepted)
                .boxed()
        },
        pushed: |overlay| on_mirror(overlay.muted(false)),
    },
    Case {
        change: "SetTargetFps",
        before: unchanged,
        apply: |bridge, _| {
            bridge
                .set_target_fps(SCENIC.into(), "primary".into(), 30)
                .map(accepted)
                .boxed()
        },
        pushed: |overlay| on_main(overlay.fps(30)),
    },
    Case {
        change: "SetMirrorTargetFps",
        before: unchanged,
        apply: |bridge, _| {
            bridge
                .set_mirror_target_fps("2".into(), 30)
                .map(accepted)
                .boxed()
        },
        pushed: |overlay| on_mirror(overlay.fps(30)),
    },
    Case {
        change: "SetAudioSuppressed",
        before: |overlay| Overlay {
            suppressed: !overlay.suppressed,
            ..overlay
        },
        apply: |bridge, overlay| {
            bridge
                .set_audio_suppressed(overlay.suppressed)
                .map(accepted)
                .boxed()
        },
        pushed: |overlay| {
            [
                on_main(overlay.muted(true)),
                on_mirror(overlay.muted(false)),
            ]
            .concat()
        },
    },
    Case {
        change: "SetAudioGain",
        before: |overlay| Overlay {
            gain: 0.25,
            ..overlay
        },
        apply: |bridge, overlay| bridge.set_audio_gain(overlay.gain).map(accepted).boxed(),
        pushed: |overlay| {
            [
                on_main(overlay.volume(0.75)),
                on_mirror(overlay.volume(0.5)),
            ]
            .concat()
        },
    },
    Case {
        change: "SetFrameRateCap",
        before: |overlay| Overlay {
            cap: Some(40),
            ..overlay
        },
        apply: |bridge, overlay| bridge.set_frame_rate_cap(overlay.cap).map(accepted).boxed(),
        pushed: |overlay| [on_main(overlay.fps(60)), on_mirror(overlay.fps(60))].concat(),
    },
];

/// The main display, which shows the wallpaper on its own, and a second
/// display that mirrors it.
fn displays() -> [DisplaySnapshotEntry; 2] {
    [
        identified("main-panel", 1, 60),
        identified("mirror-panel", 2, 60),
    ]
}

/// The two displays configured as `CASES` describes, under `overlay`.
fn configured(overlay: Overlay) -> BridgeActorState {
    let mirror = displays()[1].connected_selector();
    let app = AppConfig {
        monitors: vec![
            showing(SerializedSelector::Primary, SCENIC),
            MonitorCfg {
                selector: mirror.clone(),
                mode: "mirror".into(),
                mirror_target: Some(SerializedSelector::Primary),
                ..MonitorCfg::default()
            },
        ],
        monitor_settings: vec![MonitorSettingsCfg {
            selector: mirror,
            volume: 0.5,
            ..MonitorSettingsCfg::default()
        }],
        quality: QualityCfg {
            frame_rate_cap: overlay.cap,
            ..QualityCfg::default()
        },
        ..AppConfig::default()
    };
    let mut wallpaper = WallpaperConfig::new_for(SCENIC, "scene");
    wallpaper.audio.volume = 0.75;
    wallpaper.audio.muted = true;
    let mut state = installed(app, vec![(SCENIC, Some(wallpaper))]);
    state.audio_gain = AudioGain::new(overlay.gain).expect("a gain from 0 to 1");
    state.audio_suppressed = overlay.suppressed;
    state
}

/// Lets the first reconcile open both scenes, then has the fake show each
/// behind its handle, as the engine would.
async fn open_scenes(engine: &FakeEngineFacade, bridge: &WallpaperBridge) {
    bridge.refresh_displays().await.expect("first refresh");
    let opened = engine.calls().pop().expect("the first refresh reconciles");
    let shown = displays()
        .into_iter()
        .zip([MAIN, MIRROR])
        .map(|(display, handle)| {
            let scene = opened
                .iter()
                .find(|scene| scene.display.display_id == display.desc.display_id)
                .expect("a scene on each display");
            live(display, handle, scene, false)
        })
        .collect();
    engine.set_snapshot(shown);
}

/// Makes `case`'s change with both scenes open, then checks what the engine
/// received and that the next reconcile finds both scenes as they now run.
async fn check(case: &Case, overlay: Overlay) {
    let engine = FakeEngineFacade::default();
    let _release = EngineRelease::of(&engine);
    engine.set_snapshot(displays().to_vec());
    let fixture = bridge(&engine, configured((case.before)(overlay)), false);
    open_scenes(&engine, &fixture.bridge).await;
    let reconciles = engine.reconcile_call_count();
    let earlier = received(&engine);

    (case.apply)(&fixture.bridge, overlay).await;

    let context = format!("{} under {overlay:?}", case.change);
    assert_eq!(
        since(&earlier, received(&engine)),
        (case.pushed)(overlay),
        "{context}: pushed live"
    );
    fixture.bridge.refresh_displays().await.expect("refresh");
    assert_eq!(
        engine.reconcile_call_count(),
        reconciles,
        "{context}: the next reconcile reopened a scene as {:?}",
        engine.calls().last()
    );
}

#[tokio::test]
async fn a_live_change_pushes_what_the_next_reconcile_builds() {
    for case in &CASES {
        for overlay in OVERLAYS {
            check(case, overlay).await;
        }
    }
}
