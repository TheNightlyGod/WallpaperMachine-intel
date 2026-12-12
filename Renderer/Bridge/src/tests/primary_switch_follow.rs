//! A wallpaper saved for the primary display follows the primary display when
//! the engine's display order flips, and the former primary keeps showing it.

use tempfile::tempdir;

use super::engine_release::EngineRelease;
use super::fixture_observations::{expect_last_owner, settings_key, settings_row};
use super::fixture_values::identified;
use crate::api::{BridgeDisplayMode, BridgeErrorKind, BridgePropertyEdit, BridgePropertyValue};
use crate::config::{AppConfig, ConfigStore, MonitorCfg, SerializedSelector, WallpaperConfig};
use crate::display::DisplaySnapshotExt;
use crate::engine::FakeEngineFacade;
use crate::paths::BridgePaths;

#[tokio::test]
async fn the_primary_wallpaper_moves_with_the_primary_display() {
    let root = tempdir().unwrap();
    let home = tempdir().unwrap();
    let store = ConfigStore::open(root.path());
    store
        .save_app_config(&AppConfig {
            monitors: vec![MonitorCfg {
                selector: SerializedSelector::Primary,
                enabled: true,
                mode: "independent".to_owned(),
                wallpaper: Some("300".to_owned()),
                mirror_target: None,
            }],
            ..AppConfig::default()
        })
        .unwrap();
    store.save_wallpaper(&WallpaperConfig::new_for("300", "scene")).unwrap();

    let engine = FakeEngineFacade::default();
    let _release = EngineRelease::of(&engine);
    let (a, b) = (identified("a", 1, 60), identified("b", 3, 60));
    engine.set_snapshot_after_refresh(vec![a.clone(), b.clone()]);
    let bridge = crate::api::BridgeBuilder::new(engine.clone())
        .with_config_store(store)
        .with_paths(BridgePaths::for_home(home.path()))
        .build()
        .expect("the bridge should build");
    bridge.inject_scene_wallpaper_config_for_test("300", "Scene").await;
    bridge.bootstrap().await.expect("bootstrap should succeed");
    expect_last_owner(&engine, 1, "300");
    assert_eq!(settings_key(&bridge, "Display a").await, "primary");

    engine.set_snapshot_after_refresh(vec![b, a]);
    bridge.refresh_displays().await.expect("the refresh should succeed");

    expect_last_owner(&engine, 3, "300");
    expect_last_owner(&engine, 1, "300");
    assert_eq!(
        settings_key(&bridge, "Display b").await,
        "primary",
        "the primary role must move to the display the engine now lists first"
    );
}

#[tokio::test]
async fn mirrors_follow_later_wallpaper_changes_after_a_main_display_roundtrip() {
    let root = tempdir().unwrap();
    let home = tempdir().unwrap();
    let store = ConfigStore::open(root.path());
    let (main, left, right) = (
        identified("main", 3, 60),
        identified("left", 2, 60),
        identified("right", 1, 60),
    );
    let mirror = |selector| MonitorCfg {
        selector,
        mode: "mirror".into(),
        mirror_target: Some(SerializedSelector::Primary),
        ..MonitorCfg::default()
    };
    let left_config = mirror(left.connected_selector());
    let right_config = mirror(right.connected_selector());
    store.save_app_config(&AppConfig {
        primary_display: Some(main.connected_selector()),
        monitors: vec![
            MonitorCfg {
                wallpaper: Some("300".into()),
                ..MonitorCfg::default()
            },
            left_config.clone(),
            right_config.clone(),
        ],
        ..AppConfig::default()
    }).unwrap();
    for id in ["300", "400"] {
        store.save_wallpaper(&WallpaperConfig::new_for(id, "scene")).unwrap();
    }
    let engine = FakeEngineFacade::default();
    let _release = EngineRelease::of(&engine);
    engine.set_snapshot_after_refresh(vec![main.clone(), left.clone(), right.clone()]);
    let bridge = crate::api::BridgeBuilder::new(engine.clone())
        .with_config_store(store.clone())
        .with_paths(BridgePaths::for_home(home.path()))
        .build()
        .unwrap();
    for id in ["300", "400"] {
        bridge.inject_scene_wallpaper_config_for_test(id, "Scene").await;
    }
    bridge.bootstrap().await.unwrap();
    for id in [1, 2, 3] {
        expect_last_owner(&engine, id, "300");
    }

    engine.set_snapshot_after_refresh(vec![right.clone(), main.clone(), left.clone()]);
    bridge.refresh_displays().await.unwrap();
    engine.set_snapshot_after_refresh(vec![main, left, right]);
    bridge.refresh_displays().await.unwrap();
    let saved = store.load().unwrap().config;
    for expected in [&left_config, &right_config] {
        assert_eq!(
            saved.monitors.iter().find(|row| row.selector == expected.selector),
            Some(expected),
            "refresh saves each physical display's mirror choice"
        );
    }
    for id in [1, 2, 3] {
        expect_last_owner(&engine, id, "300");
    }

    bridge.set_display_config_enabled("400".into(), "primary".into(), true).await.unwrap();
    bridge.apply_wallpaper_options("400".into(), false).await.unwrap();
    for id in [1, 2, 3] {
        expect_last_owner(&engine, id, "400");
    }
}

#[tokio::test]
async fn choosing_a_wallpaper_while_a_mirror_is_main_replaces_its_saved_mirror() {
    let root = tempdir().unwrap();
    let home = tempdir().unwrap();
    let store = ConfigStore::open(root.path());
    let (main, mirror) = (identified("main", 3, 60), identified("mirror", 1, 60));
    let mirror_selector = mirror.connected_selector();
    store.save_app_config(&AppConfig {
        primary_display: Some(main.connected_selector()),
        monitors: vec![
            MonitorCfg {
                wallpaper: Some("300".into()),
                ..MonitorCfg::default()
            },
            MonitorCfg {
                selector: mirror_selector.clone(),
                mode: "mirror".into(),
                mirror_target: Some(SerializedSelector::Primary),
                ..MonitorCfg::default()
            },
        ],
        ..AppConfig::default()
    }).unwrap();
    for id in ["300", "400"] {
        store.save_wallpaper(&WallpaperConfig::new_for(id, "scene")).unwrap();
    }
    let engine = FakeEngineFacade::default();
    let _release = EngineRelease::of(&engine);
    engine.set_snapshot_after_refresh(vec![main.clone(), mirror.clone()]);
    let bridge = crate::api::BridgeBuilder::new(engine.clone())
        .with_config_store(store.clone())
        .with_paths(BridgePaths::for_home(home.path()))
        .build()
        .unwrap();
    for id in ["300", "400"] {
        bridge.inject_scene_wallpaper_config_for_test(id, "Scene").await;
    }
    bridge.bootstrap().await.unwrap();
    engine.set_snapshot_after_refresh(vec![mirror.clone(), main.clone()]);
    bridge.refresh_displays().await.unwrap();

    bridge.set_display_config_enabled("400".into(), "primary".into(), true).await.unwrap();
    bridge.apply_wallpaper_options("400".into(), true).await.unwrap();
    engine.set_snapshot_after_refresh(vec![main, mirror]);
    bridge.refresh_displays().await.unwrap();

    let saved = store.load().unwrap().config;
    assert_eq!(
        saved.monitors.iter().find(|row| row.selector == mirror_selector),
        Some(&MonitorCfg {
            selector: mirror_selector.clone(),
            wallpaper: Some("400".into()),
            ..MonitorCfg::default()
        })
    );
    expect_last_owner(&engine, 1, "400");
    expect_last_owner(&engine, 3, "300");
}

/// #179, playlist case: a playlist rotation lands on `primary` while macOS
/// briefly makes a mirrored display main during wake. That apply is not the
/// user's choice, so the mirror's saved block must survive it and the mirror
/// must follow the main display again once it is back.
#[tokio::test]
async fn an_automatic_apply_while_a_mirror_is_main_keeps_its_saved_mirror() {
    for earlier in [None, Some("400")] {
        assert_automatic_apply_preserves_saved_mirror(earlier).await;
    }
}

async fn assert_automatic_apply_preserves_saved_mirror(earlier: Option<&str>) {
    let root = tempdir().unwrap();
    let home = tempdir().unwrap();
    let store = ConfigStore::open(root.path());
    let (main, left, right) = (
        identified("main", 3, 60),
        identified("left", 2, 60),
        identified("right", 1, 60),
    );
    let mirror = |selector| MonitorCfg {
        selector,
        mode: "mirror".into(),
        mirror_target: Some(SerializedSelector::Primary),
        ..MonitorCfg::default()
    };
    let left_config = mirror(left.connected_selector());
    let mut right_config = mirror(right.connected_selector());
    right_config.wallpaper = earlier.map(str::to_owned);
    store.save_app_config(&AppConfig {
        primary_display: Some(main.connected_selector()),
        monitors: vec![
            MonitorCfg {
                wallpaper: Some("300".into()),
                ..MonitorCfg::default()
            },
            left_config.clone(),
            right_config.clone(),
        ],
        ..AppConfig::default()
    }).unwrap();
    for id in ["300", "400", "500"] {
        store.save_wallpaper(&WallpaperConfig::new_for(id, "scene")).unwrap();
    }
    let engine = FakeEngineFacade::default();
    let _release = EngineRelease::of(&engine);
    engine.set_snapshot_after_refresh(vec![main.clone(), left.clone(), right.clone()]);
    let bridge = crate::api::BridgeBuilder::new(engine.clone())
        .with_config_store(store.clone())
        .with_paths(BridgePaths::for_home(home.path()))
        .build()
        .unwrap();
    for id in ["300", "400", "500"] {
        bridge.inject_scene_wallpaper_config_for_test(id, "Scene").await;
    }
    bridge.bootstrap().await.unwrap();

    // Wake: the right display is main for a moment, and the playlist advances.
    engine.set_snapshot_after_refresh(vec![right.clone(), main.clone(), left.clone()]);
    bridge.refresh_displays().await.unwrap();
    bridge.set_display_config_enabled("400".into(), "primary".into(), true).await.unwrap();
    bridge.apply_wallpaper_options("400".into(), false).await.unwrap();
    assert_eq!(
        store.load().unwrap().config.monitors.iter()
            .find(|row| row.selector == right_config.selector),
        Some(&right_config),
        "the automatic apply preserves the mirror and its earlier wallpaper before handover"
    );

    // The real main display takes the role back.
    engine.set_snapshot_after_refresh(vec![main, left, right]);
    bridge.refresh_displays().await.unwrap();

    let saved = store.load().unwrap().config;
    for expected in [&left_config, &right_config] {
        assert_eq!(
            saved.monitors.iter().find(|row| row.selector == expected.selector),
            Some(expected),
            "an automatic apply while a mirror is main must not replace its saved mirror"
        );
    }
    // The real main display's own block takes the role back, and both
    // mirrors follow it again.
    for id in [1, 2, 3] {
        expect_last_owner(&engine, id, "300");
    }

    // A later rotation still reaches every mirror.
    bridge.set_display_config_enabled("500".into(), "primary".into(), true).await.unwrap();
    bridge.apply_wallpaper_options("500".into(), false).await.unwrap();
    for id in [1, 2, 3] {
        expect_last_owner(&engine, id, "500");
    }
}

/// #344: closing a MacBook lid makes an external display that was mirroring
/// `primary` the new live main display while preserving its saved mirror block
/// for restoration. Display changes on other monitors (mirroring `primary`,
/// toggling mode or enablement) must still succeed, and reopening the lid must
/// restore the original primary and all mirrors cleanly.
#[tokio::test]
async fn another_display_can_mirror_or_change_when_a_saved_mirror_becomes_primary() {
    let root = tempdir().unwrap();
    let home = tempdir().unwrap();
    let store = ConfigStore::open(root.path());
    let (builtin, ext_a, ext_b) = (
        identified("builtin", 1, 60),
        identified("ext-a", 2, 60),
        identified("ext-b", 3, 60),
    );
    let ext_a_config = MonitorCfg {
        selector: ext_a.connected_selector(),
        mode: "mirror".into(),
        mirror_target: Some(SerializedSelector::Primary),
        ..MonitorCfg::default()
    };
    let ext_b_selector = ext_b.connected_selector();
    store
        .save_app_config(&AppConfig {
            primary_display: Some(builtin.connected_selector()),
            monitors: vec![
                MonitorCfg {
                    wallpaper: Some("300".into()),
                    ..MonitorCfg::default()
                },
                ext_a_config.clone(),
                MonitorCfg {
                    selector: ext_b_selector.clone(),
                    wallpaper: Some("400".into()),
                    ..MonitorCfg::default()
                },
            ],
            ..AppConfig::default()
        })
        .unwrap();
    for id in ["300", "400", "500"] {
        store
            .save_wallpaper(&WallpaperConfig::new_for(id, "scene"))
            .unwrap();
    }

    let engine = FakeEngineFacade::default();
    let _release = EngineRelease::of(&engine);
    engine.set_snapshot_after_refresh(vec![builtin.clone(), ext_a.clone(), ext_b.clone()]);
    let bridge = crate::api::BridgeBuilder::new(engine.clone())
        .with_config_store(store.clone())
        .with_paths(BridgePaths::for_home(home.path()))
        .build()
        .unwrap();
    for id in ["300", "400", "500"] {
        bridge.inject_scene_wallpaper_config_for_test(id, "Scene").await;
    }
    bridge.bootstrap().await.unwrap();
    expect_last_owner(&engine, 1, "300");
    expect_last_owner(&engine, 2, "300");
    expect_last_owner(&engine, 3, "400");

    // Lid closes: ext_a becomes live primary while its saved mirror block stays dormant.
    engine.set_snapshot_after_refresh(vec![ext_a.clone(), ext_b.clone()]);
    bridge.refresh_displays().await.unwrap();
    assert_eq!(settings_key(&bridge, "Display ext-a").await, "primary");
    assert_eq!(settings_row(&bridge, "primary").await.mode, BridgeDisplayMode::Standalone);
    let ext_b_id = settings_key(&bridge, "Display ext-b").await;
    assert_eq!(settings_row(&bridge, &ext_b_id).await.mode, BridgeDisplayMode::Standalone);
    assert!(
        settings_row(&bridge, &ext_b_id)
            .await
            .mirror_targets
            .contains(&"primary".to_owned())
    );
    let after_close = engine.calls().pop().expect("reconcile after lid close");
    assert_eq!(
        after_close
            .iter()
            .map(|scene| scene.display.display_id)
            .collect::<Vec<_>>(),
        [3],
        "new primary whose saved block mirrors shows no scene of its own"
    );

    // Toggling enablement and display mode on display 3 must succeed.
    bridge
        .set_display_enabled(ext_b_id.clone(), false)
        .await
        .expect("disabling display 3 while display 2's saved mirror is dormant");
    bridge
        .set_display_enabled(ext_b_id.clone(), true)
        .await
        .expect("re-enabling display 3 while display 2's saved mirror is dormant");
    let mirrored_by_mode = bridge
        .set_display_mode(ext_b_id.clone(), BridgeDisplayMode::Mirror)
        .await
        .expect("setting display 3 to mirror mode");
    let mode_row = mirrored_by_mode
        .settings
        .displays
        .iter()
        .find(|row| row.display_id == ext_b_id)
        .expect("display 3 row");
    assert_eq!(mode_row.mode, BridgeDisplayMode::Mirror);
    assert_eq!(mode_row.selected_mirror_target.as_deref(), Some("primary"));

    bridge
        .set_display_mode(ext_b_id.clone(), BridgeDisplayMode::Standalone)
        .await
        .expect("returning display 3 to standalone");

    // Directly targeting the live primary ("primary") must also succeed.
    let mirrored_by_target = bridge
        .set_mirror_target(ext_b_id.clone(), "primary".into())
        .await
        .expect("setting display 3 mirror target to primary");
    let target_row = mirrored_by_target
        .settings
        .displays
        .iter()
        .find(|row| row.display_id == ext_b_id)
        .expect("display 3 row");
    assert_eq!(target_row.mode, BridgeDisplayMode::Mirror);
    assert_eq!(target_row.selected_mirror_target.as_deref(), Some("primary"));

    let saved = store.load().unwrap().config;
    assert_eq!(
        saved
            .monitors
            .iter()
            .find(|row| row.selector == ext_a_config.selector),
        Some(&ext_a_config),
        "ext_a's saved mirror block stays preserved while it is temporarily main"
    );
    let saved_ext_b = saved
        .monitors
        .iter()
        .find(|row| row.selector == ext_b_selector)
        .expect("ext_b saved block");
    assert_eq!(saved_ext_b.mode, "mirror");
    assert_eq!(saved_ext_b.mirror_target, Some(SerializedSelector::Primary));

    // An automatic apply to primary feeds display 3 too without replacing ext_a's saved mirror.
    bridge
        .set_display_config_enabled("500".into(), "primary".into(), true)
        .await
        .unwrap();
    bridge
        .apply_wallpaper_options("500".into(), false)
        .await
        .unwrap();
    expect_last_owner(&engine, 2, "500");
    expect_last_owner(&engine, 3, "500");

    // Reopen lid: built-in becomes primary again; both external displays mirror it.
    engine.set_snapshot_after_refresh(vec![builtin, ext_a, ext_b]);
    bridge.refresh_displays().await.unwrap();
    for id in [1, 2, 3] {
        expect_last_owner(&engine, id, "300");
    }
    let restored = store.load().unwrap().config;
    assert_eq!(
        restored
            .monitors
            .iter()
            .find(|row| row.selector == ext_a_config.selector),
        Some(&ext_a_config)
    );
    bridge
        .set_display_mode(ext_b_id, BridgeDisplayMode::Standalone)
        .await
        .expect("display operations remain valid after reopening the lid");
}

#[tokio::test]
async fn a_saved_mirror_targeting_another_display_stays_dormant_while_live_primary() {
    for target_is_secondary in [false, true] {
        let root = tempdir().unwrap();
        let home = tempdir().unwrap();
        let store = ConfigStore::open(root.path());
        let (builtin, ext_a, ext_b) = (
            identified("builtin", 1, 60),
            identified("ext-a", 2, 60),
            identified("ext-b", 3, 60),
        );
        let saved_target = if target_is_secondary {
            ext_b.connected_selector()
        } else {
            builtin.connected_selector()
        };
        let ext_a_config = MonitorCfg {
            selector: ext_a.connected_selector(),
            mode: "mirror".into(),
            mirror_target: Some(saved_target),
            ..MonitorCfg::default()
        };
        store
            .save_app_config(&AppConfig {
                primary_display: Some(builtin.connected_selector()),
                monitors: vec![
                    MonitorCfg {
                        wallpaper: Some("300".into()),
                        ..MonitorCfg::default()
                    },
                    ext_a_config.clone(),
                    MonitorCfg {
                        selector: ext_b.connected_selector(),
                        wallpaper: Some("400".into()),
                        ..MonitorCfg::default()
                    },
                ],
                ..AppConfig::default()
            })
            .unwrap();
        for id in ["300", "400"] {
            store
                .save_wallpaper(&WallpaperConfig::new_for(id, "scene"))
                .unwrap();
        }

        let engine = FakeEngineFacade::default();
        let _release = EngineRelease::of(&engine);
        engine.set_snapshot_after_refresh(vec![builtin.clone(), ext_a.clone(), ext_b.clone()]);
        let bridge = crate::api::BridgeBuilder::new(engine.clone())
            .with_config_store(store.clone())
            .with_paths(BridgePaths::for_home(home.path()))
            .build()
            .unwrap();
        for id in ["300", "400"] {
            bridge.inject_scene_wallpaper_config_for_test(id, "Scene").await;
        }
        bridge.bootstrap().await.unwrap();

        // Lid closes: ext_a becomes live primary. Its saved mirror target is either
        // the connected secondary ext_b or the disconnected builtin.
        engine.set_snapshot_after_refresh(vec![ext_a.clone(), ext_b.clone()]);
        bridge.refresh_displays().await.unwrap();

        let active_displays: Vec<u32> = engine
            .calls()
            .pop()
            .expect("reconcile after handover")
            .iter()
            .map(|scene| scene.display.display_id)
            .collect();
        assert_eq!(
            active_displays,
            [3],
            "ext_a must not render a ghost mirror while it is live primary (target_is_secondary={target_is_secondary})"
        );

        let ext_b_id = settings_key(&bridge, "Display ext-b").await;
        bridge
            .set_mirror_target(ext_b_id, "primary".into())
            .await
            .expect("ext_b can mirror live primary even when ext_a's saved target is disconnected or secondary");

        // Explicitly targeting live primary from its own identity selector is still rejected.
        let self_target_err = bridge
            .set_mirror_target(ext_a.connected_selector().id(), "primary".into())
            .await
            .unwrap_err();
        assert_eq!(self_target_err.kind(), BridgeErrorKind::InvalidInput);

        // Reopening the lid restores ext_a's saved mirror block intact.
        engine.set_snapshot_after_refresh(vec![builtin, ext_a, ext_b]);
        bridge.refresh_displays().await.unwrap();
        let saved = store.load().unwrap().config;
        assert_eq!(
            saved
                .monitors
                .iter()
                .find(|row| row.selector == ext_a_config.selector),
            Some(&ext_a_config)
        );
    }
}

#[tokio::test]
async fn a_dormant_primary_mirror_does_not_receive_live_mirror_controls_or_source_updates() {
    let root = tempdir().unwrap();
    let home = tempdir().unwrap();
    let store = ConfigStore::open(root.path());
    let (builtin, ext_a, ext_b) = (
        identified("builtin", 1, 60),
        identified("ext-a", 2, 60),
        identified("ext-b", 3, 60),
    );
    store
        .save_app_config(&AppConfig {
            primary_display: Some(builtin.connected_selector()),
            monitors: vec![
                MonitorCfg {
                    wallpaper: Some("300".into()),
                    ..MonitorCfg::default()
                },
                MonitorCfg {
                    selector: ext_a.connected_selector(),
                    mode: "mirror".into(),
                    mirror_target: Some(ext_b.connected_selector()),
                    ..MonitorCfg::default()
                },
                MonitorCfg {
                    selector: ext_b.connected_selector(),
                    wallpaper: Some("400".into()),
                    ..MonitorCfg::default()
                },
            ],
            ..AppConfig::default()
        })
        .unwrap();
    for id in ["300", "400"] {
        store
            .save_wallpaper(&WallpaperConfig::new_for(id, "scene"))
            .unwrap();
    }

    let engine = FakeEngineFacade::default();
    let _release = EngineRelease::of(&engine);
    engine.set_snapshot_after_refresh(vec![builtin, ext_a.clone(), ext_b.clone()]);
    let bridge = crate::api::BridgeBuilder::new(engine.clone())
        .with_config_store(store)
        .with_paths(BridgePaths::for_home(home.path()))
        .build()
        .unwrap();
    for id in ["300", "400"] {
        bridge
            .inject_scene_project_for_test(
                id,
                "Scene",
                r#"{"type":"scene","title":"Scene","general":{"properties":{"level":{"type":"slider","value":0.5,"min":0,"max":1}}}}"#,
            )
            .await;
    }
    bridge.bootstrap().await.unwrap();

    // Lid closes and an automatic apply puts wallpaper "300" on primary while preserving
    // ext_a's dormant mirror block pointing to ext_b ("400").
    let mut ext_a_live = ext_a.clone();
    ext_a_live.handle = Some(wallpaper_core::project::SceneHandle::new(200));
    let mut ext_b_live = ext_b.clone();
    ext_b_live.handle = Some(wallpaper_core::project::SceneHandle::new(300));
    engine.set_snapshot_after_refresh(vec![ext_a_live, ext_b_live]);
    bridge.refresh_displays().await.unwrap();
    bridge
        .set_display_config_enabled("300".into(), "primary".into(), true)
        .await
        .unwrap();
    bridge
        .apply_wallpaper_options("300".into(), false)
        .await
        .unwrap();
    let ext_a_handle = wallpaper_core::project::SceneHandle::new(200);
    let ext_b_handle = wallpaper_core::project::SceneHandle::new(300);

    // Property previews and audio-response toggles for "400" must only reach ext_b, not ext_a.
    let preview_before = engine.preview_property_calls().len();
    bridge
        .preview_wallpaper_properties(
            "400".into(),
            true,
            vec![BridgePropertyEdit {
                property_id: "level".into(),
                value: BridgePropertyValue::Number { value: 0.75 },
            }],
            Vec::new(),
        )
        .await
        .unwrap();
    let new_previews = &engine.preview_property_calls()[preview_before..];
    assert!(
        new_previews.iter().all(|(handle, _)| *handle == ext_b_handle),
        "dormant mirror on live primary must not receive property previews for its old source: {new_previews:?}"
    );
    assert!(!new_previews.is_empty());

    let audio_before = engine.audio_response_calls().len();
    bridge
        .set_audio_response_enabled("400".into(), false)
        .await
        .unwrap();
    let new_audio = &engine.audio_response_calls()[audio_before..];
    assert!(
        new_audio.iter().all(|(handle, _)| *handle == ext_b_handle),
        "dormant mirror on live primary must not receive audio-response updates for its old source: {new_audio:?}"
    );
    assert!(!new_audio.is_empty());

    // Mirror controls addressed to ext_a's dormant identity must not mutate the live primary scene.
    let volume_before = engine.audio_volume_calls().len();
    bridge
        .set_mirror_volume(ext_a.connected_selector().id(), 0.25)
        .await
        .unwrap();
    let new_volumes = &engine.audio_volume_calls()[volume_before..];
    assert!(
        new_volumes.iter().all(|(handle, _)| *handle != ext_a_handle),
        "mirror control on dormant live-primary block must not mutate live primary scene: {new_volumes:?}"
    );
}

#[tokio::test]
async fn a_mirror_targeting_the_live_primary_by_identity_receives_primary_updates() {
    let root = tempdir().unwrap();
    let home = tempdir().unwrap();
    let store = ConfigStore::open(root.path());
    let (builtin, ext_a, ext_b) = (
        identified("builtin", 1, 60),
        identified("ext-a", 2, 60),
        identified("ext-b", 3, 60),
    );
    store
        .save_app_config(&AppConfig {
            primary_display: Some(builtin.connected_selector()),
            monitors: vec![
                MonitorCfg {
                    wallpaper: Some("300".into()),
                    ..MonitorCfg::default()
                },
                MonitorCfg {
                    selector: ext_a.connected_selector(),
                    mode: "mirror".into(),
                    mirror_target: Some(SerializedSelector::Primary),
                    ..MonitorCfg::default()
                },
                MonitorCfg {
                    selector: ext_b.connected_selector(),
                    mode: "mirror".into(),
                    mirror_target: Some(ext_a.connected_selector()),
                    ..MonitorCfg::default()
                },
            ],
            ..AppConfig::default()
        })
        .unwrap();
    for id in ["300", "400"] {
        store
            .save_wallpaper(&WallpaperConfig::new_for(id, "scene"))
            .unwrap();
    }

    let engine = FakeEngineFacade::default();
    let _release = EngineRelease::of(&engine);
    engine.set_snapshot_after_refresh(vec![builtin, ext_a.clone(), ext_b.clone()]);
    let bridge = crate::api::BridgeBuilder::new(engine.clone())
        .with_config_store(store)
        .with_paths(BridgePaths::for_home(home.path()))
        .build()
        .unwrap();
    for id in ["300", "400"] {
        bridge
            .inject_scene_project_for_test(
                id,
                "Scene",
                r#"{"type":"scene","title":"Scene","general":{"properties":{"level":{"type":"slider","value":0.5,"min":0,"max":1}}}}"#,
            )
            .await;
    }
    bridge.bootstrap().await.unwrap();

    // Lid closes: ext_a becomes live primary (keeping its dormant mirror block),
    // automatic apply puts "400" on primary, and ext_b mirrors ext_a by identity.
    let mut ext_a_live = ext_a.clone();
    ext_a_live.handle = Some(wallpaper_core::project::SceneHandle::new(201));
    let mut ext_b_live = ext_b.clone();
    ext_b_live.handle = Some(wallpaper_core::project::SceneHandle::new(301));
    engine.set_snapshot_after_refresh(vec![ext_a_live, ext_b_live]);
    bridge.refresh_displays().await.unwrap();
    bridge
        .set_display_config_enabled("400".into(), "primary".into(), true)
        .await
        .unwrap();
    bridge
        .apply_wallpaper_options("400".into(), false)
        .await
        .unwrap();
    expect_last_owner(&engine, 2, "400");
    expect_last_owner(&engine, 3, "400");

    let audio_before = engine.audio_response_calls().len();
    bridge
        .set_audio_response_enabled("400".into(), false)
        .await
        .unwrap();
    let updated: Vec<_> = engine.audio_response_calls()[audio_before..]
        .iter()
        .map(|(handle, _)| *handle)
        .collect();
    assert!(
        updated.contains(&wallpaper_core::project::SceneHandle::new(201))
            && updated.contains(&wallpaper_core::project::SceneHandle::new(301)),
        "audio-response updates for live primary wallpaper must reach both primary and its identity-targeted mirror: {updated:?}"
    );
}
