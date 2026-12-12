//! The five process-wide renderer switches, as one table. A switch is saved
//! before it is pushed, so a save that fails never reaches the renderer and a
//! push the renderer refuses is still saved; each setter reaches its own
//! renderer call and no other; and because the switches live in C rather than
//! in the config file, bootstrap pushes every saved value back in, in a fixed
//! order, before the first scene opens.

use std::{fs, path::Path, sync::Arc};

use futures_util::future::{BoxFuture, FutureExt};
use wallpaper_core::RendererSwitch;

use super::{
    engine_release::EngineRelease,
    fixture_values::anonymous,
    live_scene_fixture::{WAIT, showing},
};
use crate::{
    BridgeError, BridgeErrorKind, BridgeSettingsSnapshot, BridgeSnapshotBundle, WallpaperBridge,
    api::BridgeBuilder,
    config::{AppConfig, ConfigStore, SerializedSelector, WallpaperConfig},
    engine::FakeEngineFacade,
    paths::BridgePaths,
};

const DISPLAY: u32 = 7;
const SCENE: &str = "100";

type Reply<'a> = BoxFuture<'a, Result<BridgeSnapshotBundle, BridgeError>>;

/// One switch: how the panel sets it, where its value shows and is saved, and
/// what the renderer was told.
#[derive(Clone, Copy)]
struct Switch {
    /// The switch the fake engine's log records for it.
    call: RendererSwitch,
    /// What a fresh install starts with.
    default: bool,
    set: for<'a> fn(&'a WallpaperBridge, bool) -> Reply<'a>,
    shown: fn(&BridgeSettingsSnapshot) -> bool,
    saved: fn(&AppConfig) -> bool,
    pushed: fn(&FakeEngineFacade) -> Vec<bool>,
}

/// Every switch, in the order bootstrap pushes them today.
fn switches() -> [Switch; 5] {
    [
        Switch {
            call: RendererSwitch::SceneOptimization,
            default: true,
            set: |bridge, on| bridge.set_scene_optimization_enabled(on).boxed(),
            shown: |settings| settings.scene_optimization_enabled,
            saved: |config| config.quality.scene_optimization_enabled,
            pushed: FakeEngineFacade::scene_optimization_calls,
        },
        Switch {
            call: RendererSwitch::SceneOnDemand,
            default: false,
            set: |bridge, on| bridge.set_scene_on_demand_enabled(on).boxed(),
            shown: |settings| settings.scene_on_demand_enabled,
            saved: |config| config.quality.scene_on_demand_enabled,
            pushed: FakeEngineFacade::scene_on_demand_calls,
        },
        Switch {
            call: RendererSwitch::VideoPlaneSampling,
            default: false,
            set: |bridge, on| bridge.set_scene_video_plane_sampling_enabled(on).boxed(),
            shown: |settings| settings.scene_video_plane_sampling_enabled,
            saved: |config| config.experimental.scene_video_plane_sampling,
            pushed: FakeEngineFacade::scene_video_plane_sampling_calls,
        },
        Switch {
            call: RendererSwitch::DisplayFraming,
            default: false,
            set: |bridge, on| bridge.set_scene_display_framing_enabled(on).boxed(),
            shown: |settings| settings.scene_display_framing_enabled,
            saved: |config| config.experimental.scene_display_framing,
            pushed: FakeEngineFacade::scene_display_framing_calls,
        },
        Switch {
            call: RendererSwitch::MetalFxUpscaling,
            default: false,
            set: |bridge, on| bridge.set_metalfx_upscaling_enabled(on).boxed(),
            shown: |settings| settings.metalfx_upscaling_enabled,
            saved: |config| config.quality.metalfx_upscaling_enabled,
            pushed: FakeEngineFacade::metalfx_upscaling_calls,
        },
    ]
}

/// A bridge on its own fake engine whose store saves under `home`.
struct Rig {
    bridge: WallpaperBridge,
    engine: FakeEngineFacade,
    _release: EngineRelease,
}

impl Rig {
    fn saving_under(home: &Path) -> Self {
        let engine = FakeEngineFacade::default();
        let release = EngineRelease::of(&engine);
        let bridge = BridgeBuilder::new(engine.clone())
            .with_paths(BridgePaths::for_home(home))
            .with_config_store(store(home))
            .with_mouse_polling_enabled(false)
            .with_power_watching_enabled(false)
            .build()
            .expect("test bridge");
        Self {
            bridge,
            engine,
            _release: release,
        }
    }
}

fn store(home: &Path) -> ConfigStore {
    ConfigStore::open(home.join("support"))
}

/// An installed scene saved on the display the fake engine reports, so that
/// bootstrap has a scene to open.
fn save_a_scene_on_the_display(home: &Path) {
    let project = BridgePaths::for_home(home)
        .steam_workshop_root()
        .join(SCENE);
    fs::create_dir_all(&project).unwrap();
    fs::write(
        project.join("project.json"),
        r#"{"type":"scene","title":"Switches","file":"scene.json"}"#,
    )
    .unwrap();
    let mut config = AppConfig::default();
    config.monitors.push(showing(
        SerializedSelector::LiveDisplayId {
            display_id: DISPLAY,
        },
        SCENE,
    ));
    store(home)
        .save_wallpaper(&WallpaperConfig::new_for(SCENE, "scene"))
        .unwrap();
    store(home).save_app_config(&config).unwrap();
}

#[tokio::test]
async fn each_switch_reaches_its_own_renderer_call_with_the_value_it_was_given() {
    for switch in switches() {
        let home = tempfile::tempdir().unwrap();
        let rig = Rig::saving_under(home.path());

        let settings = (switch.set)(&rig.bridge, !switch.default)
            .await
            .unwrap()
            .settings;
        (switch.set)(&rig.bridge, switch.default).await.unwrap();

        assert_eq!(
            (switch.shown)(&settings),
            !switch.default,
            "{:?}",
            switch.call
        );
        assert_eq!(
            rig.engine.renderer_switch_order(),
            [switch.call; 2],
            "{:?} reaches its own renderer call and no other",
            switch.call
        );
        assert_eq!(
            (switch.pushed)(&rig.engine),
            [!switch.default, switch.default],
            "{:?} pushes the value it was given",
            switch.call
        );
    }
}

#[tokio::test]
async fn a_switch_that_could_not_be_saved_changes_in_memory_and_stays_off_the_renderer() {
    for switch in switches() {
        let home = tempfile::tempdir().unwrap();
        let rig = Rig::saving_under(home.path());
        // A directory where the configuration file goes makes the save fail.
        fs::create_dir_all(home.path().join("support").join("config.toml")).unwrap();

        let error = (switch.set)(&rig.bridge, !switch.default)
            .await
            .expect_err(&format!("{:?}", switch.call));
        let settings = rig.bridge.settings_snapshot().await.unwrap();

        assert_eq!(
            error.kind(),
            BridgeErrorKind::Io,
            "{:?}: {}",
            switch.call,
            error.message()
        );
        assert_eq!(
            (switch.shown)(&settings),
            !switch.default,
            "{:?}: the change is kept in memory",
            switch.call
        );
        assert!(
            rig.engine.renderer_switch_order().is_empty(),
            "{:?}: a change that was not saved never reaches the renderer",
            switch.call
        );
    }
}

#[tokio::test]
async fn a_switch_the_renderer_refused_is_saved_and_the_refusal_returned() {
    for switch in switches() {
        let home = tempfile::tempdir().unwrap();
        let rig = Rig::saving_under(home.path());
        rig.engine.fail_next_renderer_switch();

        let error = (switch.set)(&rig.bridge, !switch.default)
            .await
            .expect_err(&format!("{:?}", switch.call));
        let settings = rig.bridge.settings_snapshot().await.unwrap();
        let saved = store(home.path()).load().unwrap().config;

        assert_eq!(error.kind(), BridgeErrorKind::Engine, "{:?}", switch.call);
        assert!(
            error.message().contains("renderer switch failed"),
            "{:?}: {}",
            switch.call,
            error.message()
        );
        assert_eq!(
            (switch.shown)(&settings),
            !switch.default,
            "{:?}: in memory",
            switch.call
        );
        assert_eq!(
            (switch.saved)(&saved),
            !switch.default,
            "{:?}: and saved",
            switch.call
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn bootstrap_pushes_every_switch_in_order_before_the_first_scene_opens() {
    let home = tempfile::tempdir().unwrap();
    save_a_scene_on_the_display(home.path());
    let rig = Rig::saving_under(home.path());
    rig.engine
        .set_snapshot_after_refresh(vec![anonymous(DISPLAY, 1.0, 60, true)]);
    let bridge = Arc::new(rig.bridge);

    let first_scene = rig.engine.block_next_reconcile();
    let bootstrapping = tokio::spawn({
        let bridge = Arc::clone(&bridge);
        async move { bridge.bootstrap().await }
    });
    assert!(
        first_scene.wait_until_blocked(WAIT),
        "bootstrap opens the saved scene"
    );

    assert_eq!(
        rig.engine.renderer_switch_order(),
        switches().map(|switch| switch.call),
        "the switches go out in today's order"
    );
    assert_eq!(
        switches().map(|switch| (switch.pushed)(&rig.engine)),
        switches().map(|switch| vec![switch.default]),
        "a fresh install pushes each switch's default"
    );
    assert_eq!(
        rig.engine.scene_resolution_calls().len(),
        1,
        "a scene sizes its render targets from the resolution when it opens"
    );
    first_scene.release();
    bootstrapping.await.unwrap().unwrap();
}

#[tokio::test]
async fn every_saved_switch_survives_a_restart_and_is_pushed_back_in() {
    let choices = switches()
        .into_iter()
        .flat_map(|switch| [(switch, !switch.default), (switch, switch.default)]);
    for (chosen, value) in choices {
        let home = tempfile::tempdir().unwrap();
        (chosen.set)(&Rig::saving_under(home.path()).bridge, value)
            .await
            .unwrap();

        let restarted = Rig::saving_under(home.path());
        let settings = restarted.bridge.bootstrap().await.unwrap().settings;

        assert_eq!(
            (chosen.shown)(&settings),
            value,
            "{:?} is read back",
            chosen.call
        );
        assert_eq!(
            switches().map(|switch| (switch.pushed)(&restarted.engine)),
            switches().map(|switch| {
                vec![if switch.call == chosen.call {
                    value
                } else {
                    switch.default
                }]
            }),
            "bootstrap pushes {:?} as saved and every other switch as a fresh install has it",
            chosen.call
        );
    }
}
