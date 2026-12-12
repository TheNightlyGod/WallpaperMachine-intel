//! What the capture backend holds, read once for each decision about the tap.

use super::AudioCaptureBackend;

/// What the backend reports right now: whether its tap runs, whether a
/// teardown left cleanup pending, and whether it idles because its target app
/// plays nothing. The three are independent and every combination is kept: a
/// tap can still run while its cleanup is pending.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct TapState {
    pub(super) running: bool,
    pub(super) cleanup: bool,
    pub(super) idle_for_target: bool,
}

impl TapState {
    pub(super) fn read<B: AudioCaptureBackend>(backend: &B) -> Self {
        Self {
            running: backend.is_running(),
            cleanup: backend.has_pending_cleanup(),
            idle_for_target: backend.is_idle_for_target(),
        }
    }

    /// Healthy capture: the tap runs and no cleanup is pending.
    pub(super) fn capturing(self) -> bool {
        self.running && !self.cleanup
    }

    /// Whether a stop has something to release: a tap, unfinished cleanup or
    /// an idle wait for the target app.
    pub(super) fn holds_resources(self) -> bool {
        self.running || self.cleanup || self.idle_for_target
    }

    /// Capture is where it was asked to be, so an owed rebuild is paid.
    pub(super) fn settled(self) -> bool {
        self.capturing() || self.idle_for_target
    }
}

/// What `sync_capture_state` asks of the backend.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum TapStep {
    /// Start a tap, once permission is confirmed.
    Start,
    /// Release whatever the backend holds.
    Stop,
    /// Leave the backend as it is.
    Keep,
}

/// The step that brings the backend to what is `wanted`. Unwanted capture
/// stops whatever the backend holds. Wanted capture starts again while cleanup
/// is pending or a rebuild is owed, and otherwise keeps a tap that has settled.
#[allow(clippy::single_call_fn)]
pub(super) fn next_step(wanted: bool, tap: TapState, rebuild_owed: bool) -> TapStep {
    if !wanted {
        return if tap.holds_resources() {
            TapStep::Stop
        } else {
            TapStep::Keep
        };
    }
    if rebuild_owed || tap.cleanup {
        return TapStep::Start;
    }
    if tap.settled() {
        TapStep::Keep
    } else {
        TapStep::Start
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_tap_state_answers_the_three_questions() {
        // (running, cleanup, idle_for_target) => (capturing, holds_resources, settled)
        let table = [
            ((false, false, false), (false, false, false)),
            ((true, false, false), (true, true, true)),
            ((false, true, false), (false, true, false)),
            ((false, false, true), (false, true, true)),
            ((true, true, false), (false, true, false)),
            ((true, false, true), (true, true, true)),
            ((false, true, true), (false, true, true)),
            ((true, true, true), (false, true, true)),
        ];
        for ((running, cleanup, idle_for_target), expected) in table {
            let tap = TapState {
                running,
                cleanup,
                idle_for_target,
            };
            let answers = (tap.capturing(), tap.holds_resources(), tap.settled());
            assert_eq!(answers, expected, "{tap:?}");
        }
    }

    #[test]
    fn next_step_for_every_input() {
        use TapStep::{Keep, Start, Stop};
        // (running, cleanup, idle_for_target) => the step when capture is not wanted,
        // not wanted with a rebuild owed, wanted, and wanted with a rebuild owed
        let table = [
            ((false, false, false), [Keep, Keep, Start, Start]),
            ((true, false, false), [Stop, Stop, Keep, Start]),
            ((false, true, false), [Stop, Stop, Start, Start]),
            ((false, false, true), [Stop, Stop, Keep, Start]),
            ((true, true, false), [Stop, Stop, Start, Start]),
            ((true, false, true), [Stop, Stop, Keep, Start]),
            ((false, true, true), [Stop, Stop, Start, Start]),
            ((true, true, true), [Stop, Stop, Start, Start]),
        ];
        let inputs = [(false, false), (false, true), (true, false), (true, true)];
        for ((running, cleanup, idle_for_target), steps) in table {
            let tap = TapState {
                running,
                cleanup,
                idle_for_target,
            };
            for ((wanted, owed), step) in inputs.into_iter().zip(steps) {
                let context = format!("{tap:?}, wanted {wanted}, owed {owed}");
                assert_eq!(next_step(wanted, tap, owed), step, "{context}");
            }
        }
    }
}
