//! Wallpaper Engine's per-wallpaper options (plan step 10.2): which rows each
//! kind of wallpaper offers, which edits the bridge refuses, Apply and Revert,
//! and the live preview of a scene, against the fake engine.

use wallpaper_core::{SceneTraits, project::SceneUserOptions};

use super::display_position::{identified_display, running};
use crate::{
    BridgeEngineOptionEdit, BridgeEngineOptionId, BridgeEngineOptions, BridgeErrorKind,
    BridgePropertyValue, WallpaperBridge,
    api::BridgeBuilder,
    config::ConfigStore,
    engine::{EngineFacade as _, FakeEngineFacade},
    paths::BridgePaths,
};

const SCENE: &str = r#"{"type":"scene","title":"Scene","file":"scene.pkg",
    "general":{"properties":{"glow":{"type":"bool","text":"Glow","value":false,"order":1}}}}"#;
const VIDEO: &str = r#"{"type":"video","title":"Clip","file":"clip.mp4","general":{"properties":{}}}"#;
const WEB: &str = r#"{"type":"web","title":"Web","file":"index.html","general":{"properties":{}}}"#;

struct Harness {
    bridge: WallpaperBridge,
    engine: FakeEngineFacade,
    paths: BridgePaths,
    _home: tempfile::TempDir,
}

/// A bridge over a home of its own whose shared assets offer the image
/// filters `amber` and `teal`.
fn harness(engine: &FakeEngineFacade) -> Harness {
    let home = tempfile::tempdir().unwrap();
    let paths = BridgePaths::for_home(home.path());
    let lut = crate::engine::lut_catalog::lut_directory(&paths.assets_root());
    std::fs::create_dir_all(&lut).unwrap();
    for name in ["teal.tex", "amber.tex"] {
        std::fs::write(lut.join(name), b"TEXV0005").unwrap();
    }
    let bridge = open_bridge(engine, &paths, home.path());
    Harness { bridge, engine: engine.clone(), paths, _home: home }
}

fn open_bridge(engine: &FakeEngineFacade, paths: &BridgePaths, home: &std::path::Path) -> WallpaperBridge {
    BridgeBuilder::new(engine.clone())
        .with_config_store(ConfigStore::open(home.join("store")))
        .with_paths(paths.clone())
        .with_mouse_polling_enabled(false)
        .with_power_watching_enabled(false)
        .build()
        .expect("bridge over a temporary home")
}

impl Harness {
    async fn options(&self, id: &str) -> Option<BridgeEngineOptions> {
        self.bridge.wallpaper_options_snapshot(id.into()).await.unwrap().engine_options
    }

    async fn edit(&self, id: &str, option: BridgeEngineOptionId, value: BridgePropertyValue) -> Result<(), crate::BridgeError> {
        self.bridge.edit_engine_option(id.into(), option, value).await.map(|_| ())
    }

    /// Wallpaper `id` applied to display 7 and running.
    async fn running_on_display(&self, id: &str, project: &str) {
        self.engine.set_snapshot(vec![identified_display(7)]);
        self.bridge.inject_scene_project_for_test(id, "Wallpaper", project).await;
        self.bridge.set_display_config_enabled(id.into(), "7".into(), true).await.unwrap();
        self.bridge.apply_wallpaper_options(id.into(), true).await.unwrap();
        self.engine.set_snapshot(running(&self.engine.rendered_scenes()));
    }
}

fn number(value: f64) -> BridgePropertyValue {
    BridgePropertyValue::Number { value }
}
fn on(value: bool) -> BridgePropertyValue {
    BridgePropertyValue::Bool { value }
}
fn text(value: &str) -> BridgePropertyValue {
    BridgePropertyValue::String { value: value.into() }
}

fn ids(options: &BridgeEngineOptions) -> Vec<BridgeEngineOptionId> {
    options.rows.iter().map(|row| row.id).collect()
}

#[tokio::test]
async fn each_kind_offers_wallpaper_engines_rows_and_a_scene_offers_mouse_parallax_from_its_file() {
    use BridgeEngineOptionId as Id;
    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    h.bridge.inject_scene_project_for_test("scene", "Scene", SCENE).await;
    h.bridge.inject_scene_project_for_test("parallax", "Scene", SCENE).await;
    h.bridge.inject_scene_project_for_test("video", "Clip", VIDEO).await;
    h.bridge.inject_scene_project_for_test("web", "Web", WEB).await;
    engine.set_scene_traits(h.paths.project_json("parallax"), SceneTraits { camera_parallax_offered: true });

    let scene = h.options("scene").await.expect("a scene has options");
    assert_eq!(
        ids(&scene),
        [Id::ColorEnabled, Id::Brightness, Id::Contrast, Id::Saturation, Id::HueShift, Id::ImageFilter,
         Id::FilterStrength, Id::FlipHorizontal, Id::PlaybackRate]
    );
    assert_eq!(scene.image_filters, ["amber", "teal"]);
    let parallax = h.options("parallax").await.unwrap();
    assert!(ids(&parallax).contains(&Id::MouseParallax));
    let video = h.options("video").await.unwrap();
    assert!(ids(&video).contains(&Id::PlaybackRate));
    assert!(!ids(&video).contains(&Id::MouseParallax));
    assert!(h.options("web").await.is_none());

    // Read once per version of the scene file, not on every snapshot.
    let reads = engine.scene_traits_reads().len();
    h.options("parallax").await;
    assert_eq!(engine.scene_traits_reads().len(), reads);
}

#[tokio::test]
async fn rows_are_enabled_by_the_colour_switch_and_the_chosen_filter() {
    use BridgeEngineOptionId as Id;
    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    h.bridge.inject_scene_project_for_test("scene", "Scene", SCENE).await;
    let row = |options: &BridgeEngineOptions, id| options.rows.iter().find(|row| row.id == id).unwrap().clone();

    let options = h.options("scene").await.unwrap();
    assert!(!row(&options, Id::Brightness).enabled);
    assert!(!row(&options, Id::FilterStrength).enabled);
    assert!(row(&options, Id::FlipHorizontal).enabled);
    assert_eq!(row(&options, Id::FilterStrength).default_value, number(100.0));

    h.edit("scene", Id::ColorEnabled, on(true)).await.unwrap();
    h.edit("scene", Id::ImageFilter, text("amber")).await.unwrap();
    let options = h.options("scene").await.unwrap();
    assert!(row(&options, Id::Brightness).enabled);
    assert!(row(&options, Id::FilterStrength).enabled);
    assert!(row(&options, Id::ColorEnabled).modified);
    assert_eq!(row(&options, Id::ImageFilter).value, text("amber"));
    assert!(h.bridge.wallpaper_options_snapshot("scene".into()).await.unwrap().dirty);
}

#[tokio::test]
async fn edits_the_wallpaper_does_not_take_are_refused_and_change_nothing() {
    use BridgeEngineOptionId as Id;
    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    h.bridge.inject_scene_project_for_test("scene", "Scene", SCENE).await;
    h.bridge.inject_scene_project_for_test("video", "Clip", VIDEO).await;
    h.bridge.inject_scene_project_for_test("web", "Web", WEB).await;

    let refused = [
        ("web", Id::FlipHorizontal, on(true)),
        ("scene", Id::MouseParallax, on(false)),
        ("video", Id::MouseParallax, on(false)),
        ("scene", Id::ColorEnabled, number(1.0)),
        ("scene", Id::Brightness, on(true)),
        ("scene", Id::Brightness, number(f64::NAN)),
        ("scene", Id::Brightness, number(100.5)),
        ("scene", Id::PlaybackRate, number(9.0)),
        ("scene", Id::PlaybackRate, number(201.0)),
        ("scene", Id::ImageFilter, text("violet")),
        ("scene", Id::ImageFilter, text("../amber")),
        ("scene", Id::ImageFilter, number(1.0)),
        ("missing", Id::FlipHorizontal, on(true)),
    ];
    for (id, option, value) in refused {
        let error = h.edit(id, option, value.clone()).await.expect_err(&format!("{id} {option:?} {value:?}"));
        assert_eq!(error.kind(), BridgeErrorKind::InvalidInput, "{id} {option:?}");
    }
    assert!(!h.bridge.wallpaper_options_snapshot("scene".into()).await.unwrap().dirty);
    assert!(h.bridge.restore_all_engine_option_defaults("web".into()).await.is_err());
    assert!(h.bridge.restore_engine_option_default("video".into(), Id::MouseParallax).await.is_err());

    h.edit("scene", Id::ImageFilter, text("")).await.unwrap();
    h.edit("scene", Id::PlaybackRate, number(10.0)).await.unwrap();
    h.edit("video", Id::PlaybackRate, number(200.0)).await.unwrap();
}

#[tokio::test]
async fn apply_loads_the_scene_with_the_options_and_revert_puts_the_saved_ones_back() {
    use BridgeEngineOptionId as Id;
    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    h.running_on_display("100", SCENE).await;
    assert_eq!(engine.rendered_scenes()[0].user_options, SceneUserOptions::default());

    h.edit("100", Id::ColorEnabled, on(true)).await.unwrap();
    h.edit("100", Id::Brightness, number(60.0)).await.unwrap();
    h.edit("100", Id::PlaybackRate, number(150.0)).await.unwrap();
    assert_eq!(engine.rendered_scenes()[0].user_options, SceneUserOptions::default(), "an edit waits for Apply");
    h.bridge.apply_wallpaper_options("100".into(), true).await.unwrap();
    let applied = engine.rendered_scenes()[0].user_options.clone();
    assert!(applied.color_enabled);
    assert_eq!((applied.brightness, applied.playback_rate), (60.0, 150.0));

    h.edit("100", Id::FlipHorizontal, on(true)).await.unwrap();
    h.bridge.cancel_wallpaper_options("100".into()).await.unwrap();
    let options = h.options("100").await.unwrap();
    let flip = options.rows.iter().find(|row| row.id == Id::FlipHorizontal).unwrap();
    assert_eq!(flip.value, on(false));
    assert!(!h.bridge.wallpaper_options_snapshot("100".into()).await.unwrap().dirty);

    h.bridge.restore_all_engine_option_defaults("100".into()).await.unwrap();
    h.bridge.apply_wallpaper_options("100".into(), true).await.unwrap();
    assert_eq!(engine.rendered_scenes()[0].user_options, SceneUserOptions::default());
}

#[tokio::test]
async fn a_row_waits_for_apply_from_its_edit_until_apply_or_revert() {
    use BridgeEngineOptionId as Id;
    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    h.running_on_display("100", SCENE).await;
    let staged = |options: &BridgeEngineOptions| -> Vec<BridgeEngineOptionId> {
        options.rows.iter().filter(|row| row.staged).map(|row| row.id).collect()
    };
    let flip = |options: &BridgeEngineOptions| options.rows.iter().find(|row| row.id == Id::FlipHorizontal).unwrap().clone();
    assert!(staged(&h.options("100").await.unwrap()).is_empty(), "nothing waits before an edit");

    h.edit("100", Id::FlipHorizontal, on(true)).await.unwrap();
    assert_eq!(staged(&h.options("100").await.unwrap()), [Id::FlipHorizontal], "only the edited row waits");
    h.bridge.apply_wallpaper_options("100".into(), true).await.unwrap();
    let applied = h.options("100").await.unwrap();
    assert!(staged(&applied).is_empty(), "Apply saves it");
    assert!(flip(&applied).modified, "saved away from its default, it stays modified");

    h.edit("100", Id::FlipHorizontal, on(false)).await.unwrap();
    let back = h.options("100").await.unwrap();
    assert_eq!(staged(&back), [Id::FlipHorizontal], "set back to its default, it still waits");
    assert!(!flip(&back).modified);
    h.bridge.cancel_wallpaper_options("100".into()).await.unwrap();
    let reverted = h.options("100").await.unwrap();
    assert!(staged(&reverted).is_empty(), "Revert drops it");
    assert_eq!(flip(&reverted).value, on(true), "and puts the saved value back");
}

#[tokio::test]
async fn a_scene_is_shown_the_pending_options_and_the_saved_ones_when_the_preview_ends() {
    use BridgeEngineOptionId as Id;
    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    h.running_on_display("100", SCENE).await;
    let handle = engine.display_snapshot()[0].handle.unwrap();

    // Nothing edited and nothing shown: the engine is not asked.
    h.bridge.preview_wallpaper_properties("100".into(), true, Vec::new(), Vec::new()).await.unwrap();
    assert!(engine.preview_user_options_calls().is_empty());

    h.edit("100", Id::FlipHorizontal, on(true)).await.unwrap();
    let dragged = vec![BridgeEngineOptionEdit { option: Id::PlaybackRate, value: number(40.0) }];
    h.bridge.preview_wallpaper_properties("100".into(), true, Vec::new(), dragged).await.unwrap();
    let (shown_on, shown) = engine.preview_user_options_calls().last().cloned().unwrap();
    assert_eq!(shown_on, handle);
    assert!(shown.flip_horizontal);
    assert_eq!(shown.playback_rate, 40.0);
    assert!(h.options("100").await.unwrap().rows.iter().all(|row| row.id != Id::PlaybackRate || row.value == number(100.0)),
        "a value being shown is not an edit");

    h.bridge.preview_wallpaper_properties("100".into(), false, Vec::new(), Vec::new()).await.unwrap();
    let (_, saved) = engine.preview_user_options_calls().last().cloned().unwrap();
    assert_eq!(saved, SceneUserOptions::default());

    // A pending value the option does not take refuses the call before any
    // scene is told anything.
    let before = engine.preview_user_options_calls().len();
    let bad = vec![BridgeEngineOptionEdit { option: Id::Brightness, value: number(400.0) }];
    assert!(h.bridge.preview_wallpaper_properties("100".into(), true, Vec::new(), bad).await.is_err());
    assert_eq!(engine.preview_user_options_calls().len(), before);
}

#[tokio::test]
async fn the_preview_window_export_carries_the_pending_options_and_the_filter_file() {
    use BridgeEngineOptionId as Id;
    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    h.bridge.inject_scene_project_for_test("scene", "Scene", SCENE).await;
    h.bridge.inject_scene_project_for_test("web", "Web", WEB).await;
    h.edit("scene", Id::ImageFilter, text("amber")).await.unwrap();

    let dragged = vec![BridgeEngineOptionEdit { option: Id::FilterStrength, value: number(25.0) }];
    let preview = h.bridge.wallpaper_preview("scene".into(), "primary".into(), Vec::new(), dragged).await.unwrap();
    let options = preview.engine_options.expect("a scene preview has options");
    assert_eq!((options.image_filter.as_str(), options.filter_strength), ("amber", 25.0));
    let lut = preview.lut_path.expect("the chosen filter's file exists");
    assert!(lut.ends_with("materials/lut/amber.tex"), "{lut}");

    let web = h.bridge.wallpaper_preview("web".into(), "primary".into(), Vec::new(), Vec::new()).await.unwrap();
    assert!(web.engine_options.is_none() && web.lut_path.is_none());
}

#[tokio::test]
async fn a_scenes_lock_screen_export_carries_its_options_and_quality_and_no_border() {
    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    h.running_on_display("scene", SCENE).await;
    let lock = h.bridge.lock_screen_scenes().await.unwrap();
    let lock = lock.iter().find(|row| row.wallpaper_id == "scene").expect("the scene is exported");
    assert!(lock.engine_options.is_some());
    assert!(lock.scene_quality.is_some());
    assert!(lock.border_color.is_none());
}

fn install_preset(paths: &BridgePaths, id: &str, base: &str, preset: serde_json::Value) {
    let mut manifest: serde_json::Value = serde_json::from_str(base).unwrap();
    manifest["preset"] = preset;
    let path = paths.project_json(id);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, manifest.to_string()).unwrap();
}

#[tokio::test]
async fn authored_image_filters_follow_the_shared_assets_without_losing_other_defaults() {
    use BridgeEngineOptionId as Id;
    use serde_json::json;

    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    let id = "100";
    engine.set_snapshot(vec![identified_display(7)]);
    install_preset(&h.paths, id, SCENE, json!({"wec_e": true, "wec_hue": 82, "wcc_v": "violet", "wcc_amt": 37}));
    let manifest = std::fs::read(h.paths.project_json(id)).unwrap();
    h.bridge.refresh_library().await.unwrap();
    let preview = h.bridge.wallpaper_preview(id.into(), "7".into(), vec![], vec![]).await.unwrap();
    let options = preview.engine_options.unwrap();
    assert_eq!((options.color_enabled, options.hue_shift, options.filter_strength), (true, 82.0, 37.0));
    assert!(options.image_filter.is_empty() && preview.lut_path.is_none());
    let rows = h.options(id).await.unwrap().rows;
    assert_eq!(rows.iter().find(|row| row.id == Id::ImageFilter).unwrap().default_value, text(""));
    assert!(!rows.iter().find(|row| row.id == Id::FilterStrength).unwrap().enabled);

    h.bridge.set_display_config_enabled(id.into(), "7".into(), true).await.unwrap();
    h.bridge.apply_wallpaper_options(id.into(), true).await.unwrap();
    let active = &engine.rendered_scenes()[0].user_options;
    assert!(active.lut.is_empty());
    assert_eq!((active.color_enabled, active.hue), (true, 82.0));

    let filter = crate::engine::lut_catalog::lut_file(&h.paths.assets_root(), "violet").unwrap();
    h.bridge.set_presentation_unloaded(true).await.unwrap();
    std::fs::write(&filter, b"TEXV0005").unwrap();
    h.bridge.set_presentation_unloaded(false).await.unwrap();
    assert_eq!(engine.rendered_scenes()[0].user_options.lut, "violet");
    let lock = h.bridge.lock_screen_scenes().await.unwrap();
    assert_eq!(lock[0].engine_options.as_ref().unwrap().image_filter, "violet");
    let preview = h.bridge.wallpaper_preview(id.into(), "7".into(), vec![], vec![]).await.unwrap();
    assert_eq!(preview.engine_options.unwrap().image_filter, "violet");
    assert!(preview.lut_path.unwrap().ends_with("materials/lut/violet.tex"));

    h.bridge.set_presentation_unloaded(true).await.unwrap();
    std::fs::remove_file(&filter).unwrap();
    h.bridge.set_presentation_unloaded(false).await.unwrap();
    let active = &engine.rendered_scenes()[0].user_options;
    assert!(active.lut.is_empty());
    assert_eq!((active.color_enabled, active.hue), (true, 82.0));
    let preview = h.bridge.wallpaper_preview(id.into(), "7".into(), vec![], vec![]).await.unwrap();
    assert!(preview.engine_options.unwrap().image_filter.is_empty() && preview.lut_path.is_none());
    assert_eq!(std::fs::read(h.paths.project_json(id)).unwrap(), manifest);
}

#[tokio::test]
async fn native_exports_revalidate_preset_filters_when_shared_assets_appear() {
    use serde_json::json;

    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    let dedicated = "101";
    let assigned = "102";
    engine.set_snapshot(vec![identified_display(7)]);
    install_preset(&h.paths, dedicated, SCENE, json!({"wec_e": true, "wcc_v": "violet", "wcc_amt": 40}));
    install_preset(&h.paths, assigned, SCENE, json!({"wec_e": true, "wcc_v": "violet", "wcc_amt": 60}));
    h.bridge.refresh_library().await.unwrap();
    h.bridge.set_display_config_enabled(assigned.into(), "7".into(), true).await.unwrap();
    h.bridge.apply_wallpaper_options(assigned.into(), true).await.unwrap();

    let exported = h.bridge.native_wallpaper_scenes(dedicated.into()).await.unwrap();
    assert!(exported[0].engine_options.as_ref().unwrap().image_filter.is_empty());
    let lock = h.bridge.lock_screen_scenes().await.unwrap();
    assert!(lock[0].engine_options.as_ref().unwrap().image_filter.is_empty());

    let filter = crate::engine::lut_catalog::lut_file(&h.paths.assets_root(), "violet").unwrap();
    std::fs::write(&filter, b"TEXV0005").unwrap();

    let exported = h.bridge.native_wallpaper_scenes(dedicated.into()).await.unwrap();
    assert_eq!(exported[0].engine_options.as_ref().unwrap().image_filter, "violet");
    let lock = h.bridge.lock_screen_scenes().await.unwrap();
    assert_eq!(lock[0].engine_options.as_ref().unwrap().image_filter, "violet");
}

#[tokio::test]
async fn reimported_defaults_matching_saved_overrides_can_still_be_restored() {
    use BridgeEngineOptionId as Id;
    use serde_json::json;

    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    let id = "100";
    let selected = |options: BridgeEngineOptions| {
        options.rows.into_iter().filter(|row| matches!(row.id, Id::Contrast | Id::HueShift)).collect::<Vec<_>>()
    };
    install_preset(&h.paths, id, SCENE, json!({"wec_e": true, "wec_con": 70, "wec_hue": 96}));
    h.bridge.refresh_library().await.unwrap();
    h.edit(id, Id::Contrast, number(85.0)).await.unwrap();
    h.edit(id, Id::HueShift, number(50.0)).await.unwrap();
    h.bridge.apply_wallpaper_options(id.into(), true).await.unwrap();

    install_preset(&h.paths, id, SCENE, json!({"wec_e": true, "wec_con": 85, "wec_hue": 50}));
    h.bridge.refresh_library().await.unwrap();
    let saved = selected(h.options(id).await.unwrap());
    assert_eq!(saved.len(), 2);
    assert!(saved.iter().all(|row| row.value == row.default_value && row.modified && !row.staged));

    for id_to_restore in [Id::Contrast, Id::HueShift] {
        h.bridge.restore_engine_option_default(id.into(), id_to_restore).await.unwrap();
    }
    let restored = selected(h.options(id).await.unwrap());
    assert!(restored.iter().all(|row| row.value == row.default_value && !row.modified && row.staged));
    h.bridge.apply_wallpaper_options(id.into(), true).await.unwrap();

    install_preset(&h.paths, id, SCENE, json!({"wec_e": true, "wec_con": 67, "wec_hue": 77}));
    h.bridge.refresh_library().await.unwrap();
    let rows = selected(h.options(id).await.unwrap());
    assert_eq!([rows[0].value.clone(), rows[1].value.clone()], [number(67.0), number(77.0)]);
    assert!(rows.iter().all(|row| !row.modified && !row.staged));
}

#[tokio::test]
async fn workshop_preset_scene_defaults_reach_preview_and_playback_and_saved_neutral_edits_survive_refresh() {
    use BridgeEngineOptionId as Id;
    use serde_json::json;

    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    let id = "100";
    let row = |options: &BridgeEngineOptions, id| options.rows.iter().find(|row| row.id == id).unwrap().clone();
    engine.set_snapshot(vec![identified_display(7)]);
    install_preset(&h.paths, id, SCENE, json!({"wec_e": true, "wec_hue": 96}));
    h.bridge.refresh_library().await.unwrap();

    let preview = h.bridge.wallpaper_preview(id.into(), "7".into(), vec![], vec![]).await.unwrap();
    let authored = preview.engine_options.unwrap();
    assert_eq!((authored.color_enabled, authored.hue_shift), (true, 96.0));
    let rows = h.options(id).await.unwrap();
    let hue = row(&rows, Id::HueShift);
    assert_eq!(hue.value, number(96.0));
    assert_eq!(hue.default_value, hue.value);
    assert!(hue.enabled && !hue.modified && !hue.staged);

    h.bridge.set_display_config_enabled(id.into(), "7".into(), true).await.unwrap();
    h.bridge.apply_wallpaper_options(id.into(), true).await.unwrap();
    let active = engine.rendered_scenes();
    assert_eq!((active[0].user_options.color_enabled, active[0].user_options.hue), (true, 96.0));
    engine.set_snapshot(running(&active));

    h.edit(id, Id::ColorEnabled, on(false)).await.unwrap();
    h.edit(id, Id::HueShift, number(50.0)).await.unwrap();
    let rows = h.options(id).await.unwrap();
    let hue = row(&rows, Id::HueShift);
    assert_eq!(hue.value, number(50.0));
    assert!(hue.modified && hue.staged);
    h.bridge.preview_wallpaper_properties(id.into(), true, vec![], vec![]).await.unwrap();
    let (_, shown) = engine.preview_user_options_calls().last().cloned().unwrap();
    assert_eq!((shown.color_enabled, shown.hue), (false, 50.0));
    h.bridge.preview_wallpaper_properties(id.into(), false, vec![], vec![]).await.unwrap();
    let (_, restored) = engine.preview_user_options_calls().last().cloned().unwrap();
    assert_eq!((restored.color_enabled, restored.hue), (true, 96.0));
    h.bridge.apply_wallpaper_options(id.into(), true).await.unwrap();
    assert_eq!(engine.rendered_scenes()[0].user_options, SceneUserOptions::default());

    install_preset(&h.paths, id, SCENE, json!({"wec_e": true, "wec_hue": 82, "wec_con": 65}));
    h.bridge.refresh_library().await.unwrap();
    let refreshed = h.options(id).await.unwrap();
    assert_eq!(row(&refreshed, Id::HueShift).default_value, number(82.0));
    assert_eq!(row(&refreshed, Id::HueShift).value, number(50.0));
    assert_eq!(row(&refreshed, Id::Contrast).value, number(65.0));

    let reopened = open_bridge(&engine, &h.paths, h._home.path());
    reopened.refresh_library().await.unwrap();
    let preview = reopened.wallpaper_preview(id.into(), "7".into(), vec![], vec![]).await.unwrap();
    let saved = preview.engine_options.unwrap();
    assert_eq!((saved.color_enabled, saved.hue_shift, saved.contrast), (false, 50.0, 65.0));

    reopened.restore_engine_option_default(id.into(), Id::HueShift).await.unwrap();
    let options = reopened.wallpaper_options_snapshot(id.into()).await.unwrap().engine_options.unwrap();
    assert_eq!(row(&options, Id::HueShift).value, number(82.0));
    assert_eq!(row(&options, Id::ColorEnabled).value, on(false));
    reopened.restore_all_engine_option_defaults(id.into()).await.unwrap();
    reopened.apply_wallpaper_options(id.into(), true).await.unwrap();
    let lock = reopened.lock_screen_scenes().await.unwrap();
    let saved = lock[0].engine_options.as_ref().unwrap();
    assert_eq!((saved.color_enabled, saved.hue_shift, saved.contrast), (true, 82.0, 65.0));
    let active = &engine.rendered_scenes()[0].user_options;
    assert_eq!((active.color_enabled, active.hue, active.contrast), (true, 82.0, 65.0));
}

#[tokio::test]
async fn workshop_preset_video_defaults_reach_preview_and_native_playback_with_legacy_saved_options() {
    use serde_json::json;

    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    let id = "200";
    install_preset(&h.paths, id, VIDEO, json!({
        "wec_e": true, "wec_brs": 67, "wec_con": "bad", "wec_sa": 123,
        "wec_hue": 75, "wcc_v": "amber", "wcc_amt": 25, "alignmentfliph": true,
    }));
    std::fs::write(h.paths.project_json(id).with_file_name("clip.mp4"), b"video").unwrap();
    let store = ConfigStore::open(h._home.path().join("store"));
    let legacy = serde_json::from_value(json!({"workshop_id": id, "type": "video", "engine_options": {
        "color_enabled": false, "brightness": 50, "contrast": 50, "saturation": 50,
        "hue_shift": 50, "image_filter": "", "filter_strength": 100, "flip_horizontal": false,
        "mouse_parallax": true, "playback_rate": 150,
    }})).unwrap();
    store.save_wallpaper(&legacy).unwrap();
    engine.set_snapshot(vec![identified_display(7)]);
    h.bridge.refresh_library().await.unwrap();
    let preview = h.bridge.wallpaper_preview(id.into(), "7".into(), vec![], vec![]).await.unwrap();
    let options = preview.engine_options.unwrap();
    assert!(options.color_enabled);
    assert!(!options.flip_horizontal);
    assert_eq!((options.brightness, options.contrast, options.saturation, options.hue_shift), (67.0, 50.0, 100.0, 75.0));
    assert_eq!((options.image_filter.as_str(), options.filter_strength, options.playback_rate), ("amber", 25.0, 150.0));
    assert!(preview.lut_path.unwrap().ends_with("materials/lut/amber.tex"));

    h.bridge.set_display_config_enabled(id.into(), "7".into(), true).await.unwrap();
    h.bridge.apply_wallpaper_options(id.into(), true).await.unwrap();
    let playback = h.bridge.native_video_wallpapers().await.unwrap();
    assert_eq!(playback[0].engine_options, options);
}

#[tokio::test]
async fn a_running_scene_takes_the_defaults_of_a_manifest_rewritten_under_it() {
    use serde_json::json;

    let engine = FakeEngineFacade::default();
    let h = harness(&engine);
    let id = "100";
    engine.set_snapshot(vec![identified_display(7)]);
    // An import that kept none of the preset's colour options, applied and running.
    let manifest = h.paths.project_json(id);
    std::fs::create_dir_all(manifest.parent().unwrap()).unwrap();
    std::fs::write(&manifest, SCENE).unwrap();
    h.bridge.refresh_library().await.unwrap();
    h.bridge.set_display_config_enabled(id.into(), "7".into(), true).await.unwrap();
    h.bridge.apply_wallpaper_options(id.into(), true).await.unwrap();
    assert_eq!(engine.rendered_scenes()[0].user_options, SceneUserOptions::default());
    engine.set_snapshot(running(&engine.rendered_scenes()));

    // The same refresh with nothing rewritten leaves the scene alone.
    let reconciles = engine.reconcile_call_count();
    h.bridge.refresh_library().await.unwrap();
    assert_eq!(engine.reconcile_call_count(), reconciles);

    // Reinstalled with the options: the scene on screen takes them without another Apply.
    install_preset(&h.paths, id, SCENE, json!({"wec_e": true, "wec_brs": 58, "wec_con": 50, "wec_sa": 12,
        "wec_hue": 0, "wcc_v": "amber", "wcc_amt": 100}));
    h.bridge.refresh_library().await.unwrap();
    let shown = &engine.rendered_scenes()[0].user_options;
    assert_eq!((shown.color_enabled, shown.brightness, shown.saturation, shown.hue), (true, 58.0, 12.0, 0.0));
    assert_eq!((shown.lut.as_str(), shown.lut_strength), ("amber", 100.0));
    assert!(h.options(id).await.unwrap().rows.iter().all(|row| !row.modified && !row.staged));
}
