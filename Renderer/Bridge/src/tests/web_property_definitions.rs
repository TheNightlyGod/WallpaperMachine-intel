//! What a web page is handed in `applyUserProperties`.
//!
//! Wallpaper Engine passes each property as its project.json definition with
//! the current `value` in it, and pages read the definition: a combo's
//! `options`, a slider's `min` and `max`. A page that is sent only `value` and
//! `type` throws on its first combo and applies nothing at all. Wallpaper Engine
//! also passes a built-in `audioprocessing` toggle to projects that declare
//! `supportsaudioprocessing`, which pages that draw audio gate on; the project
//! never lists it, so a host that forwards only authored properties leaves such
//! a page permanently silent.

use serde_json::{Value, json};
use wallpaper_core::{DisplayDesc, DisplayIdentity, DisplaySnapshotEntry};

use crate::{
    BridgePropertyValue,
    api::{BridgeBuilder, WallpaperBridge},
    engine::FakeEngineFacade,
};

const PROJECT: &str = r#"{
    "type":"web",
    "title":"Spectrum",
    "file":"index.html",
    "general":{
        "supportsaudioprocessing":true,
        "properties":{
            "section":{"type":"group","text":"Look","order":0},
            "palette":{"type":"combo","text":"Palette","order":1,"value":"cool",
                       "options":[{"label":"Cool","value":"cool"},{"label":"Warm","value":"warm"}]},
            "bars":{"type":"combo","text":"Bar count","order":2,"value":32,
                    "options":[{"label":"Few","value":16},{"label":"Many","value":32},{"label":"Lots","value":64}]},
            "gain":{"type":"slider","text":"Gain","order":3,"value":1.5,
                    "min":0,"max":4,"step":0.25,"precision":2,"fraction":true},
            "glow":{"type":"bool","text":"Glow","order":4,"value":true,
                    "condition":"palette.value == 'warm'"},
            "tint":{"type":"color","text":"Tint","order":5,"value":"1 0.5 0"},
            "backdrop":{"type":"file","text":"Backdrop","order":6,"fileType":"video"}
        }
    }
}"#;

const WITHOUT_AUDIO_PROCESSING: &str = r#"{
    "type":"web",
    "title":"Still",
    "file":"index.html",
    "general":{"properties":{
        "palette":{"type":"combo","text":"Palette","order":1,"value":"cool",
                   "options":[{"label":"Cool","value":"cool"}]}
    }}
}"#;

const AUTHORED_AUDIO_PROCESSING: &str = r#"{
    "type":"web",
    "title":"Authored",
    "file":"index.html",
    "general":{
        "supportsaudioprocessing":true,
        "properties":{
            "audioprocessing":{"type":"bool","text":"Visualizer","order":1,"value":false}
        }
    }
}"#;

fn display_snapshot(display_id: u32) -> DisplaySnapshotEntry {
    let desc =
        DisplayDesc::with_identity(display_id, DisplayIdentity::default(), 0, 0, 1920, 1080, 1.0)
            .with_refresh_rate(60);
    DisplaySnapshotEntry {
        identity: DisplayIdentity::default(),
        desc,
        handle: None,
        accepts_pointer_input: false,
        paused: false,
        window_active: true,
        assignment: None,
    }
}

async fn bridge_with(project: &str) -> WallpaperBridge {
    let engine = FakeEngineFacade::default();
    engine.set_snapshot(vec![display_snapshot(7)]);
    let bridge = BridgeBuilder::new(engine)
        .with_state(crate::actor::state::BridgeActorState::default())
        .build()
        .expect("tokio runtime and config load for wallpaper bridge");
    bridge
        .inject_scene_project_for_test("300", "Web", project)
        .await;
    bridge
        .set_display_config_enabled("300".into(), "7".into(), true)
        .await
        .unwrap();
    bridge.apply_wallpaper_options("300".into(), true).await.unwrap();
    bridge
}

async fn page_properties(bridge: &WallpaperBridge) -> Value {
    let web = bridge.web_wallpapers().await.unwrap();
    serde_json::from_str(&web[0].properties_json).unwrap()
}

async fn lock_screen_properties(bridge: &WallpaperBridge) -> Value {
    let exported = bridge.lock_screen_scenes().await.unwrap();
    serde_json::from_str(exported[0].properties_json.as_deref().unwrap()).unwrap()
}

async fn preview_properties(bridge: &WallpaperBridge) -> Value {
    let preview = bridge
        .wallpaper_preview("300".into(), "7".into(), Vec::new(), Vec::new())
        .await
        .unwrap();
    serde_json::from_str(&preview.properties_json).unwrap()
}

fn palette_options() -> Value {
    json!([
        { "label": "Cool", "value": "cool" },
        { "label": "Warm", "value": "warm" },
    ])
}

fn bar_options() -> Value {
    json!([
        { "label": "Few", "value": 16 },
        { "label": "Many", "value": 32 },
        { "label": "Lots", "value": 64 },
    ])
}

#[tokio::test]
async fn every_combo_reaches_the_page_with_its_options_in_their_authored_json_types() {
    let bridge = bridge_with(PROJECT).await;

    let properties = page_properties(&bridge).await;

    assert_eq!(properties["palette"]["options"], palette_options());
    assert_eq!(
        properties["bars"]["options"],
        bar_options(),
        "a numeric option value stays a number, which is what the page compares against"
    );
}

#[tokio::test]
async fn a_slider_reaches_the_page_with_its_range_and_step() {
    let bridge = bridge_with(PROJECT).await;

    let gain = page_properties(&bridge).await["gain"].clone();

    assert_eq!(gain["type"], "slider");
    assert_eq!(gain["min"], 0.0);
    assert_eq!(gain["max"], 4.0);
    assert_eq!(gain["step"], 0.25);
    assert_eq!(gain["precision"], 2);
    assert_eq!(gain["fraction"], true);
}

#[tokio::test]
async fn the_authored_text_order_and_condition_reach_the_page() {
    let bridge = bridge_with(PROJECT).await;

    let properties = page_properties(&bridge).await;

    assert_eq!(properties["palette"]["text"], "Palette");
    assert_eq!(properties["palette"]["order"], 1.0);
    assert_eq!(properties["bars"]["order"], 2.0);
    assert_eq!(properties["glow"]["condition"], "palette.value == 'warm'");
    assert!(
        properties["palette"].get("condition").is_none(),
        "an unconditional property must not be given a condition"
    );
    assert!(properties.get("section").is_none(), "group rows are not user properties");
}

#[tokio::test]
async fn a_file_property_reaches_the_page_with_its_authored_file_type_beside_the_media_filter() {
    let bridge = bridge_with(PROJECT).await;

    let backdrop = page_properties(&bridge).await["backdrop"].clone();

    assert_eq!(backdrop["type"], "file");
    assert_eq!(backdrop["fileType"], "video", "the key project.json and Wallpaper Engine use");
    assert_eq!(backdrop["fileFilter"], "video", "the key the host reads");
    assert_eq!(backdrop["value"], "");
}

#[tokio::test]
async fn editing_a_property_changes_its_value_and_leaves_its_definition_alone() {
    let bridge = bridge_with(PROJECT).await;
    let before = page_properties(&bridge).await;
    assert_eq!(before["palette"]["value"], "cool");
    assert_eq!(before["bars"]["value"], 32);
    assert_eq!(before["gain"]["value"], 1.5);

    for (id, value) in [
        ("palette", BridgePropertyValue::String { value: "warm".into() }),
        ("bars", BridgePropertyValue::String { value: "64".into() }),
        ("gain", BridgePropertyValue::Number { value: 3.0 }),
    ] {
        bridge.edit_property("300".into(), id.into(), value).await.unwrap();
    }
    bridge.apply_wallpaper_options("300".into(), true).await.unwrap();
    let after = page_properties(&bridge).await;

    assert_eq!(after["palette"]["value"], "warm");
    assert_eq!(after["bars"]["value"], 64);
    assert_eq!(after["gain"]["value"], 3.0);
    assert_eq!(after["palette"]["options"], palette_options());
    assert_eq!(after["bars"]["options"], bar_options());
    assert_eq!(after["gain"]["max"], 4.0);
    for id in ["palette", "bars", "gain"] {
        let mut definition = after[id].clone();
        let mut authored = before[id].clone();
        let _ = definition.as_object_mut().unwrap().remove("value");
        let _ = authored.as_object_mut().unwrap().remove("value");
        assert_eq!(definition, authored, "{id} keeps its definition when its value changes");
    }
}

#[tokio::test]
async fn audio_processing_is_on_for_a_project_that_supports_it_and_follows_the_audio_response_setting() {
    let bridge = bridge_with(PROJECT).await;

    assert_eq!(
        page_properties(&bridge).await["audioprocessing"],
        json!({ "value": true, "type": "bool" }),
        "a page that gates drawing on it would otherwise never draw"
    );

    bridge.set_audio_response_enabled("300".into(), false).await.unwrap();
    assert_eq!(
        page_properties(&bridge).await["audioprocessing"],
        json!({ "value": false, "type": "bool" })
    );

    bridge.set_audio_response_enabled("300".into(), true).await.unwrap();
    assert_eq!(page_properties(&bridge).await["audioprocessing"]["value"], true);
}

#[tokio::test]
async fn audio_processing_is_not_passed_to_a_project_that_does_not_declare_support() {
    let bridge = bridge_with(WITHOUT_AUDIO_PROCESSING).await;

    let properties = page_properties(&bridge).await;

    assert!(properties.get("audioprocessing").is_none());
    assert_eq!(properties["palette"]["value"], "cool");
    assert_eq!(
        properties["palette"]["options"],
        json!([{ "label": "Cool", "value": "cool" }]),
        "the definition does not depend on the project declaring audio processing"
    );
}

#[tokio::test]
async fn an_authored_audio_processing_property_is_passed_as_authored() {
    let bridge = bridge_with(AUTHORED_AUDIO_PROCESSING).await;

    let properties = page_properties(&bridge).await;

    assert_eq!(
        properties["audioprocessing"]["value"], false,
        "the wallpaper's audio response setting must not replace a property the project declares"
    );
    assert_eq!(properties["audioprocessing"]["text"], "Visualizer");
}

#[tokio::test]
async fn the_lock_screen_export_carries_the_definition_and_audio_processing() {
    let bridge = bridge_with(PROJECT).await;

    let properties = lock_screen_properties(&bridge).await;

    assert_eq!(properties["palette"]["options"], palette_options());
    assert_eq!(properties["audioprocessing"], json!({ "value": true, "type": "bool" }));
    assert_eq!(properties, page_properties(&bridge).await);

    bridge.set_audio_response_enabled("300".into(), false).await.unwrap();
    assert_eq!(lock_screen_properties(&bridge).await["audioprocessing"]["value"], false);
}

#[tokio::test]
async fn the_preview_carries_the_definition_and_audio_processing() {
    let bridge = bridge_with(PROJECT).await;

    let properties = preview_properties(&bridge).await;

    assert_eq!(properties["palette"]["options"], palette_options());
    assert_eq!(properties["bars"]["options"], bar_options());
    assert_eq!(properties["audioprocessing"], json!({ "value": true, "type": "bool" }));

    bridge.set_audio_response_enabled("300".into(), false).await.unwrap();
    assert_eq!(preview_properties(&bridge).await["audioprocessing"]["value"], false);
}
