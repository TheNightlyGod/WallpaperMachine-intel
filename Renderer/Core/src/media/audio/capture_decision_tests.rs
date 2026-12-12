//! The decision `AudioCaptureController::sync_capture_state` makes, as a truth
//! table. Each row gives a fresh controller a backend that reports one tap state,
//! with or without an owed rebuild, and asks for capture or not through
//! `set_scene_capturing`. The row lists what the backend was asked to do and
//! what the controller is left with.
use std::sync::Mutex;

use super::*;
use Answer::{Denied, Fails, Idles, Unknown, Works};
use Call::{HasPermission, Start, Stop};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Call {
    HasPermission,
    Start,
    Stop,
}

/// How the scripted backend answers a permission check, a start or a stop.
#[derive(Clone, Copy, Debug)]
enum Answer {
    /// Permission is held; a start runs a healthy tap and a stop releases it all.
    Works,
    /// Permission is not held.
    Denied,
    /// The permission check fails.
    Unknown,
    /// Permission is held, but the start or the stop fails and changes nothing.
    Fails,
    /// Permission is held, and the start finds the target app silent and idles.
    Idles,
}

/// What the backend reports. All eight combinations occur in the table.
#[derive(Clone, Copy, Debug)]
struct Tap {
    running: bool,
    idle_for_target: bool,
    cleanup: bool,
}

const fn reported(running: bool, idle_for_target: bool, cleanup: bool) -> Tap {
    Tap {
        running,
        idle_for_target,
        cleanup,
    }
}

// R: the tap runs. I: the backend idles for its target app. C: cleanup is pending.
const NONE: Tap = reported(false, false, false);
const R: Tap = reported(true, false, false);
const I: Tap = reported(false, true, false);
const C: Tap = reported(false, false, true);
const RI: Tap = reported(true, true, false);
const RC: Tap = reported(true, false, true);
const IC: Tap = reported(false, true, true);
const RIC: Tap = reported(true, true, true);

const NOTHING: &[Call] = &[];
const ASK: &[Call] = &[HasPermission];
const START: &[Call] = &[HasPermission, Start];
const STOP: &[Call] = &[Stop];

/// Capture wanted, the tap state, a rebuild owed and how the backend answers;
/// then what the backend was asked to do, whether the call failed, whether a
/// rebuild is still owed and whether capture runs.
#[derive(Clone, Copy, Debug)]
struct Row(bool, Tap, bool, Answer, &'static [Call], bool, bool, bool);

const TABLE: [Row; 45] = [
    // Not wanted: whatever the backend holds is stopped, and an owed rebuild is dropped.
    Row(false, NONE, false, Works, NOTHING, false, false, false),
    Row(false, R, false, Works, STOP, false, false, false),
    Row(false, I, false, Works, STOP, false, false, false),
    Row(false, C, false, Works, STOP, false, false, false),
    Row(false, RI, false, Works, STOP, false, false, false),
    Row(false, RC, false, Works, STOP, false, false, false),
    Row(false, IC, false, Works, STOP, false, false, false),
    Row(false, RIC, false, Works, STOP, false, false, false),
    Row(false, NONE, true, Works, NOTHING, false, false, false),
    Row(false, R, true, Works, STOP, false, false, false),
    Row(false, I, true, Works, STOP, false, false, false),
    Row(false, C, true, Works, STOP, false, false, false),
    Row(false, RI, true, Works, STOP, false, false, false),
    Row(false, RC, true, Works, STOP, false, false, false),
    Row(false, IC, true, Works, STOP, false, false, false),
    Row(false, RIC, true, Works, STOP, false, false, false),
    // Wanted: a running or idling tap without pending cleanup is kept; anything
    // else starts once permission is confirmed.
    Row(true, NONE, false, Works, START, false, false, true),
    Row(true, R, false, Works, NOTHING, false, false, true),
    Row(true, I, false, Works, NOTHING, false, false, false),
    Row(true, C, false, Works, START, false, false, true),
    Row(true, RI, false, Works, NOTHING, false, false, true),
    Row(true, RC, false, Works, START, false, false, true),
    Row(true, IC, false, Works, START, false, false, true),
    Row(true, RIC, false, Works, START, false, false, true),
    // Wanted with a rebuild owed: every tap starts again, and the healthy start pays it.
    Row(true, NONE, true, Works, START, false, false, true),
    Row(true, R, true, Works, START, false, false, true),
    Row(true, I, true, Works, START, false, false, true),
    Row(true, C, true, Works, START, false, false, true),
    Row(true, RI, true, Works, START, false, false, true),
    Row(true, RC, true, Works, START, false, false, true),
    Row(true, IC, true, Works, START, false, false, true),
    Row(true, RIC, true, Works, START, false, false, true),
    // Without permission nothing starts, and the owed rebuild is paid only by a
    // tap that already captures or idles.
    Row(true, NONE, true, Denied, ASK, false, true, false),
    Row(true, R, true, Denied, ASK, false, false, true),
    Row(true, I, true, Denied, ASK, false, false, false),
    Row(true, C, true, Denied, ASK, false, true, false),
    Row(true, RI, true, Denied, ASK, false, false, true),
    Row(true, RC, true, Denied, ASK, false, true, false),
    Row(true, IC, true, Denied, ASK, false, false, false),
    Row(true, RIC, true, Denied, ASK, false, false, false),
    // A failure is returned and pays nothing, even on a capturing tap, and a failed
    // start never owes a rebuild by itself; an unwanted tap's owed rebuild is
    // dropped even when its stop fails.
    Row(true, R, true, Unknown, ASK, true, true, true),
    Row(true, R, true, Fails, START, true, true, true),
    Row(true, C, false, Fails, START, true, false, false),
    Row(false, R, true, Fails, STOP, true, false, true),
    // A start that finds the target app silent idles, and that pays the owed rebuild.
    Row(true, NONE, true, Idles, START, false, false, false),
];

struct Consumer;

impl AudioFrameConsumer for Consumer {
    fn submit_audio_frames(&self, _: InterleavedStereoF32<'_>) -> Result<(), AudioCaptureError> {
        Ok(())
    }

    fn submit_mono_audio_frames(&self, _: MonoPcmF32<'_>) -> Result<(), AudioCaptureError> {
        Ok(())
    }
}

/// Reports the tap state a row gives it, answers the way the row says, and
/// records every permission check, start and stop.
struct ScriptedBackend {
    tap: Tap,
    answer: Answer,
    calls: Arc<Mutex<Vec<Call>>>,
}

impl ScriptedBackend {
    /// Records `call`; unless the row makes it fail, the backend then reports `after`.
    fn act(&mut self, call: Call, after: Tap) -> Result<(), AudioCaptureError> {
        self.calls.lock().unwrap().push(call);
        if matches!(self.answer, Fails) {
            return Err(AudioCaptureError::Platform("scripted failure".into()));
        }
        self.tap = after;
        Ok(())
    }
}

impl AudioCaptureBackend for ScriptedBackend {
    fn has_permission(&self) -> Result<bool, AudioCaptureError> {
        self.calls.lock().unwrap().push(HasPermission);
        match self.answer {
            Denied => Ok(false),
            Unknown => Err(AudioCaptureError::Platform(
                "scripted permission failure".into(),
            )),
            Works | Fails | Idles => Ok(true),
        }
    }

    fn request_permission(&mut self) -> Result<bool, AudioCaptureError> {
        unreachable!("no row asks for permission")
    }

    fn start(&mut self, _: Arc<dyn AudioFrameConsumer>) -> Result<(), AudioCaptureError> {
        let after = if matches!(self.answer, Idles) { I } else { R };
        self.act(Start, after)
    }

    fn stop(&mut self) -> Result<(), AudioCaptureError> {
        self.act(Stop, NONE)
    }

    fn is_running(&self) -> bool {
        self.tap.running
    }

    fn has_pending_cleanup(&self) -> bool {
        self.tap.cleanup
    }

    fn is_idle_for_target(&self) -> bool {
        self.tap.idle_for_target
    }
}

type Calls = Arc<Mutex<Vec<Call>>>;

/// A controller over a backend that reports `tap` and answers with `answer`,
/// and the backend's record of calls, which outlives the controller.
fn scripted(tap: Tap, answer: Answer) -> (AudioCaptureController<ScriptedBackend>, Calls) {
    let calls = Calls::default();
    let backend = ScriptedBackend {
        tap,
        answer,
        calls: Arc::clone(&calls),
    };
    let controller = AudioCaptureController::new(Arc::new(Consumer), backend);
    (controller, calls)
}

#[derive(Debug, PartialEq, Eq)]
struct Outcome {
    saw: Vec<Call>,
    failed: bool,
    owed: bool,
    capturing: bool,
}

#[test]
fn each_tap_state_gets_the_step_and_settlement_in_the_table() {
    for row in TABLE {
        let Row(wanted, tap, owed, answer, saw, failed, still_owed, capturing) = row;
        let (mut controller, calls) = scripted(tap, answer);
        controller.restart_pending = owed;

        let result = controller.set_scene_capturing(SceneHandle::new(1), wanted);

        let actual = Outcome {
            saw: calls.lock().unwrap().clone(),
            failed: result.is_err(),
            owed: controller.restart_pending,
            capturing: controller.is_capturing(),
        };
        let expected = Outcome {
            saw: saw.to_vec(),
            failed,
            owed: still_owed,
            capturing,
        };
        assert_eq!(actual, expected, "{row:?}");
    }
}

#[test]
fn dropping_the_controller_stops_whatever_the_backend_still_holds() {
    // (tap, what dropping the controller asks of the backend)
    let table = [
        (NONE, NOTHING),
        (R, STOP),
        (I, STOP),
        (C, STOP),
        (RI, STOP),
        (RC, STOP),
        (IC, STOP),
        (RIC, STOP),
    ];
    for (tap, saw) in table {
        let (controller, calls) = scripted(tap, Works);
        drop(controller);
        assert_eq!(*calls.lock().unwrap(), saw, "{tap:?}");
    }
}
