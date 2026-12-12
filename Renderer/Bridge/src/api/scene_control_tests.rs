//! The seventeen live scene controls on the fake engine the bridge's tests drive.
//!
//! A live control is one change to one open scene: a volume, a position, a
//! pointer edge. The fake writes the controls a scene assignment carries into
//! the scene's remembered assignment, and only once the call runs, whether it
//! is called directly or through the `ArcEngineFacade` the bridge holds. With a
//! fault armed it refuses the capture switch, a position and a render scale; a
//! refused position or render scale is still recorded as asked for, and the
//! position is not remembered. The fake registers a scene for capture by that
//! scene's own last accepted change, and holds the capture switch on request.

use std::{
    task::{Context, Poll},
    time::Duration,
};

use futures_util::{FutureExt, future::BoxFuture, task::noop_waker_ref};
use wallpaper_core::{
    DisplayDesc, DisplayIdentity, DisplaySnapshotEntry, EngineError, WallpaperAssignment,
    media::{MediaPollResult, audio::AudioVolume},
    project::{ScalingMode, SceneFraming, SceneHandle, SceneTemplate},
};

use super::ArcEngineFacade;
use crate::engine::{EngineFacade, FakeEngineFacade};

type Call<T> = BoxFuture<'static, Result<T, EngineError>>;

/// One live control: how the bridge sends it and what the fake remembers of it.
struct Control {
    send: fn(&dyn EngineFacade, SceneHandle) -> Call<()>,
    /// The named setter that sends it, which names the control when it is refused.
    setter: &'static str,
    /// What the fake writes into the scene's remembered assignment.
    remembered: Option<fn(&mut SceneTemplate)>,
}

const POSITION: SceneFraming = SceneFraming {
    pan_x: 0.2,
    pan_y: 0.8,
};
const DRAG: SceneFraming = SceneFraming {
    pan_x: 0.7,
    pan_y: 0.3,
};
const MEDIA_EVENT: &str = r#"{"type":"playback","state":"playing"}"#;

const CONTROLS: [Control; 17] = [
    Control {
        send: |engine, handle| engine.update_media(handle, true, MediaPollResult::default()),
        setter: "update_media",
        remembered: None,
    },
    Control {
        send: |engine, handle| engine.set_audio_volume(handle, quarter_volume()),
        setter: "set_audio_volume",
        remembered: Some(|template| template.audio_volume = quarter_volume()),
    },
    Control {
        send: |engine, handle| engine.set_audio_muted(handle, true),
        setter: "set_audio_muted",
        remembered: Some(|template| template.audio_muted = true),
    },
    Control {
        send: |engine, handle| engine.set_audio_response_enabled(handle, true),
        setter: "set_audio_response_enabled",
        remembered: Some(|template| template.audio_response_enabled = true),
    },
    Control {
        send: |engine, handle| engine.set_media_integration_enabled(handle, true),
        setter: "set_media_integration_enabled",
        remembered: Some(|template| template.media_integration_enabled = true),
    },
    Control {
        send: |engine, handle| engine.submit_media_event_json(handle, MEDIA_EVENT.to_owned()),
        setter: "submit_media_event_json",
        remembered: None,
    },
    Control {
        send: |engine, handle| engine.apply_system_media_artwork(handle, 2, 1, vec![9; 8]),
        setter: "apply_system_media_artwork",
        remembered: None,
    },
    Control {
        send: |engine, handle| engine.set_audio_capture_enabled(handle, true),
        setter: "set_audio_capture_enabled",
        remembered: None,
    },
    Control {
        send: |engine, handle| engine.set_scaling_mode(handle, ScalingMode::Fit),
        setter: "set_scaling_mode",
        remembered: Some(|template| template.scaling_mode = ScalingMode::Fit),
    },
    Control {
        send: |engine, handle| engine.set_scaling_factor(handle, 1.75),
        setter: "set_scaling_factor",
        remembered: Some(|template| template.scaling_factor = 1.75),
    },
    Control {
        send: |engine, handle| engine.set_framing(handle, POSITION),
        setter: "set_framing",
        remembered: Some(|template| template.framing = POSITION),
    },
    Control {
        send: |engine, handle| engine.preview_framing(handle, DRAG),
        setter: "preview_framing",
        remembered: None,
    },
    Control {
        send: |engine, handle| engine.set_fps(handle, 24),
        setter: "set_fps",
        remembered: Some(|template| template.fps = 24),
    },
    Control {
        send: |engine, handle| engine.set_render_scale(handle, 0.5),
        setter: "set_render_scale",
        remembered: None,
    },
    Control {
        send: |engine, handle| engine.set_mouse_position(handle, 0.25, 0.75),
        setter: "set_mouse_position",
        remembered: None,
    },
    Control {
        send: |engine, handle| engine.set_mouse_button(handle, 2, true),
        setter: "set_mouse_button",
        remembered: None,
    },
    Control {
        send: |engine, handle| engine.set_mouse_entered(handle, true),
        setter: "set_mouse_entered",
        remembered: None,
    },
];

fn quarter_volume() -> AudioVolume {
    AudioVolume::try_from(0.25).expect("a quarter is a valid volume")
}

fn scene_handle() -> SceneHandle {
    SceneHandle::new(41)
}

fn template() -> SceneTemplate {
    SceneTemplate::builder("/workshop/content/431960/live/project.json")
        .build()
        .expect("a scene path alone builds a template")
}

/// A display showing a scene of its own, on `scene_handle()`.
fn scene_row(template: SceneTemplate) -> DisplaySnapshotEntry {
    DisplaySnapshotEntry {
        identity: DisplayIdentity::default(),
        desc: DisplayDesc::new(1, 0, 0, 1920, 1080, 2.0),
        handle: Some(scene_handle()),
        accepts_pointer_input: false,
        paused: false,
        window_active: true,
        assignment: Some(WallpaperAssignment::Direct(template)),
    }
}

fn fake_with_scene() -> FakeEngineFacade {
    let fake = FakeEngineFacade::default();
    fake.set_snapshot(vec![scene_row(template())]);
    fake
}

/// Runs a call that nothing holds; the fake finishes it at once.
fn run<T>(call: Call<T>) -> Result<T, EngineError> {
    call.now_or_never().expect("nothing holds this call")
}

fn registered(fake: &FakeEngineFacade, handle: SceneHandle) -> bool {
    run(fake.audio_capture_registered(handle)).expect("the fake always answers")
}

#[test]
fn directly_or_wrapped_the_fake_remembers_only_what_an_assignment_carries_once_the_call_runs() {
    let routes: [fn(&FakeEngineFacade) -> Box<dyn EngineFacade>; 2] = [
        |fake| Box::new(fake.clone()),
        |fake| Box::new(ArcEngineFacade::new(fake.clone())),
    ];
    for route in routes {
        for control in &CONTROLS {
            let fake = fake_with_scene();
            let call = (control.send)(route(&fake).as_ref(), scene_handle());
            assert_eq!(
                fake.display_snapshot(),
                vec![scene_row(template())],
                "nothing is remembered before the call runs"
            );
            run(call).expect("a control nothing refuses is applied");
            let mut expected = template();
            if let Some(remember) = control.remembered {
                remember(&mut expected);
                assert_ne!(
                    expected,
                    template(),
                    "a remembered value must differ from the default"
                );
            }
            assert_eq!(fake.display_snapshot(), vec![scene_row(expected)]);
        }
    }
}

#[test]
fn with_every_fault_armed_only_capture_framing_and_render_scale_are_refused() {
    let mut refused = Vec::new();
    for control in &CONTROLS {
        let fake = fake_with_scene();
        fake.fail_next_pause();
        fake.fail_next_display_pause();
        fake.fail_next_suspend();
        fake.fail_next_disable_capture();
        fake.fail_next_framing();
        fake.fail_next_render_scale();
        fake.fail_next_property_preview();
        fake.fail_next_close();
        fake.fail_next_refresh();
        fake.fail_reconcile_with("reconcile refused");
        fake.fail_audio_capture_with(Some("capture refused".to_owned()));
        if let Err(error) = run((control.send)(&fake, scene_handle())) {
            assert!(matches!(error, EngineError::Platform(_)), "{error:?}");
            refused.push(control.setter);
        }
    }
    assert_eq!(
        refused,
        vec![
            "set_audio_capture_enabled",
            "set_framing",
            "set_render_scale"
        ]
    );
}

#[test]
fn a_refused_position_is_recorded_as_asked_for_and_not_remembered() {
    let fake = fake_with_scene();
    fake.fail_next_framing();

    let result = run(fake.set_framing(scene_handle(), POSITION));

    assert!(
        matches!(result, Err(EngineError::Platform(_))),
        "{result:?}"
    );
    assert_eq!(fake.framing_calls(), vec![(scene_handle(), POSITION)]);
    assert_eq!(fake.display_snapshot(), vec![scene_row(template())]);
}

#[test]
fn a_refused_render_scale_is_recorded_as_asked_for() {
    let fake = fake_with_scene();
    fake.fail_next_render_scale();

    let result = run(fake.set_render_scale(scene_handle(), 0.5));

    assert!(
        matches!(result, Err(EngineError::Platform(_))),
        "{result:?}"
    );
    assert_eq!(fake.render_scale_calls(), vec![(scene_handle(), 0.5)]);
}

#[test]
fn a_refused_capture_change_is_not_recorded_and_each_fault_refuses_one_direction() {
    let fake = fake_with_scene();
    let scene = scene_handle();
    fake.fail_audio_capture_with(Some("capture refused".to_owned()));

    let capture = run(fake.set_audio_capture_enabled(scene, true));
    assert!(
        matches!(capture, Err(EngineError::Platform(_))),
        "{capture:?}"
    );
    assert!(
        !registered(&fake, scene),
        "a refused capture registers nothing"
    );
    run(fake.set_audio_capture_enabled(scene, false)).expect("a capture fault refuses no release");

    fake.fail_audio_capture_with(None);
    fake.fail_next_disable_capture();
    run(fake.set_audio_capture_enabled(scene, true)).expect("a release fault refuses no capture");
    let release = run(fake.set_audio_capture_enabled(scene, false));
    assert!(
        matches!(release, Err(EngineError::Platform(_))),
        "{release:?}"
    );

    assert_eq!(
        fake.audio_capture_calls(),
        vec![(scene, false), (scene, true)]
    );
    assert!(
        registered(&fake, scene),
        "a refused release leaves the capture registered"
    );
}

#[test]
fn a_scene_is_registered_for_capture_by_its_own_last_accepted_change() {
    let fake = FakeEngineFacade::default();
    let (one, other) = (SceneHandle::new(1), SceneHandle::new(2));
    assert!(!registered(&fake, one));

    run(fake.set_audio_capture_enabled(one, true)).expect("capture is applied");
    assert!(registered(&fake, one));
    assert!(!registered(&fake, other));

    run(fake.set_audio_capture_enabled(other, true)).expect("capture is applied");
    run(fake.set_audio_capture_enabled(one, false)).expect("release is applied");
    assert!(!registered(&fake, one));
    assert!(registered(&fake, other));
}

#[test]
fn only_the_capture_switch_waits_for_its_hold_and_records_once_released() {
    let fake = fake_with_scene();
    let hold = fake.block_next_audio_capture();
    let mut waiting = Vec::new();
    for control in &CONTROLS {
        let mut call = (control.send)(&fake, scene_handle());
        match call.poll_unpin(&mut Context::from_waker(noop_waker_ref())) {
            Poll::Ready(result) => result.expect("a control nothing holds is applied"),
            Poll::Pending => waiting.push(call),
        }
    }
    assert_eq!(waiting.len(), 1, "one control waits for the capture hold");
    assert!(hold.wait_until_blocked(Duration::ZERO));
    assert!(
        fake.audio_capture_calls().is_empty(),
        "a held capture is not recorded yet"
    );

    hold.release();
    run(waiting.remove(0)).expect("a released capture is applied");

    assert_eq!(fake.audio_capture_calls(), vec![(scene_handle(), true)]);
}
