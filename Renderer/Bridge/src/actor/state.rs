use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex},
    time::Instant,
};

use super::state_values::{self, PreparedApply};
use crate::state::drafts::{self, WallpaperOptionsDraft};
use wallpaper_core::project::{SceneDesc, WallpaperProjectType};

use crate::{
    api::{
        BridgeDisplaySettingsRow, BridgeError, BridgePlaybackState, BridgePropertyEdit,
        BridgeQualityThrottleCause,
        BridgeWallpaperEntry, BridgeWallpaperKind,
    },
    config::{AppConfig, QualityInForce, SerializedSelector, WallpaperConfig},
    project::{ProjectModel, localization::FALLBACK_LOCALE},
};

#[allow(clippy::struct_excessive_bools)]
#[derive(Clone, Debug)]
pub struct BridgeActorState {
    pub(crate) shader_cache_size: Arc<Mutex<Option<(Instant, u64)>>>,
    pub playback_state: BridgePlaybackState,
    /// Global presentation suspension: display sleep or session lock, where no
    /// display can show a wallpaper pixel at all.
    pub presentation_suspended: bool,
    /// Presentation is unloaded: scene runtimes and host wallpaper windows are
    /// closed to free memory, while config and assignments stay put. Distinct
    /// from suspension, which keeps the runtimes and only stops them drawing.
    pub presentation_unloaded: bool,
    /// Transient mute applied on top of each wallpaper's saved mute. Never
    /// persisted. A user unmute while this is set stays muted until it clears.
    pub audio_suppressed: bool,
    /// Transient gain applied on top of each wallpaper's saved volume, for a
    /// host that wants wallpapers turned down without muting them. Never
    /// persisted. A volume the user saves while it is set plays reduced until
    /// it clears.
    pub audio_gain: crate::engine::AudioGain,
    /// Why the host currently asks for the reduced-quality profile, beyond the
    /// battery mode the user saved. Empty by default and never persisted, like
    /// `audio_suppressed`: the host reports the conditions again at every
    /// start.
    pub quality_throttle: BTreeSet<BridgeQualityThrottleCause>,
    /// Languages a wallpaper's own label tables are read in, most preferred
    /// first, as Wallpaper Engine locale codes. Supplied by the host from the
    /// app's language and never persisted, like `audio_suppressed`. English is
    /// always in the list as the fallback.
    pub label_locales: Vec<String>,
    /// Displays suspended on their own, by occlusion for example. Kept apart
    /// from the global flag so one hidden screen cannot pause a visible one,
    /// and from `playback_state` so resuming visibility never clears the user's
    /// own pause.
    pub suspended_displays: BTreeSet<u32>,
    /// Whether a diagnostic session asked the renderer to count its work. Off
    /// by default; nothing counts and nothing is reported until it is on.
    pub renderer_counters_enabled: bool,
    /// Wallpapers the load journal holds back: the app died while opening
    /// them in consecutive sessions. Activation plans skip them until the
    /// user applies one again. Nothing here is persisted; the journal is.
    pub held_wallpapers: BTreeSet<String>,
    pub selected_wallpaper_id: Option<String>,
    pub active_wallpaper_ids: Vec<String>,
    pub errors: Vec<String>,
    pub library: Vec<BridgeWallpaperEntry>,
    /// Whether `library` came from a successful scan of the workshop root.
    /// Only then does a wallpaper missing from it mean the files are gone.
    pub library_scanned: bool,
    /// The saved application settings.
    /// The display blocks, the power policy and the UI preferences
    /// are all part of it.
    pub app_config: AppConfig,
    /// The saved settings of each wallpaper, keyed by workshop id.
    /// Drafts start from these and write back to them.
    /// A wallpaper without an entry has never been configured.
    pub wallpaper_configs: BTreeMap<String, WallpaperConfig>,
    /// The editor's working copy per wallpaper: the saved settings plus the
    /// edits that wait for Apply. Each draft keeps both copies side by side
    /// so a cancel can return to the saved one.
    pub wallpaper_drafts: BTreeMap<String, WallpaperOptionsDraft>,
    /// The parsed project of each library wallpaper, keyed by workshop id.
    /// The property editor and the scene builder both read it.
    /// It is filled when the library is scanned.
    pub project_models: BTreeMap<String, ProjectModel>,
    /// The display rows as last published, keyed by display id.
    /// A display operation falls back to them when the engine lists no
    /// displays at all, so a request can still be resolved then.
    pub display_settings: BTreeMap<String, BridgeDisplaySettingsRow>,
    /// Where the machine gets its power from, as last sampled.
    pub power_source: crate::power::PowerSource,
    /// Playback was paused by the battery policy, not by the user.
    /// Only a pause the policy made is undone when it lets go.
    /// A pause the user made stays.
    pub auto_paused_for_battery: bool,
    /// While set, the battery policy does not pause playback.
    /// External power clears it, and so does leaving the pause mode.
    /// The policy sets and reads it; the host does not.
    pub battery_pause_suppressed: bool,
    /// The first power sample has been applied.
    /// Until it has, `power_source` is only its default.
    /// See `apply_startup_power_source`.
    pub startup_power_sample_received: bool,
    /// A scene has presented its first frame.
    /// The startup pause on battery waits for it.
    /// It is reported by the host through the first-frame callback.
    pub initial_frame_ready: bool,
    /// Started on battery with the pause mode: the pause waits for the first
    /// frame. It is set by `apply_startup_power_source`
    /// and cleared when the frame arrives.
    pub pending_battery_pause_after_initial_frame: bool,
    /// The previous session ended with the user's own pause in force
    /// (`general.paused`): it returns once the first frame is up, as the
    /// battery pause does, so a launch never leaves a display without one.
    /// Cleared when it is applied or the user plays or pauses first.
    pub pending_user_pause_after_initial_frame: bool,
    /// The user's latest Play/Pause failed to reach the saved configuration,
    /// so the same choice made again writes it once more.
    pub user_pause_unsaved: bool,
    /// The library filter: whether wallpapers of each kind are listed.
    /// They are saved with the app settings, and `filter_enabled`
    /// answers for a kind.
    pub filter_scene: bool,
    pub filter_video: bool,
    pub filter_webpage: bool,
    pub filter_unknown: bool,
    /// Web pages that have registered an audio listener, keyed by wallpaper id
    /// and then by the display their web view renders on.
    ///
    /// A web wallpaper has no scene handle, so it is invisible to the
    /// handle-based audio accounting. Without this the system capture tap
    /// would stay shut for a display showing nothing but web wallpapers.
    pub web_audio_subscribers: BTreeMap<String, BTreeSet<u32>>,
    /// The sandboxed lock-screen / screen-saver extension currently has an
    /// active, unpaused audio-reading surface and needs the main app's system
    /// audio tap to stay open even while desktop presentation is suspended.
    pub lock_screen_audio_active: bool,
    /// The image filters the shared assets offer, read again when their folder
    /// changes (see [`crate::engine::lut_catalog::LutCatalog::refreshed`]).
    /// Refreshed on library scan and when a wallpaper's options are opened.
    pub lut_catalog: Option<crate::engine::lut_catalog::LutCatalog>,
    /// What each scene's own file says about the options Wallpaper Engine
    /// offers for it, refreshed at the same moments as `lut_catalog`.
    pub scene_traits: crate::engine::scene_traits::SceneTraitsCache,
}

impl Default for BridgeActorState {
    fn default() -> Self {
        Self {
            shader_cache_size: Arc::default(),
            playback_state: BridgePlaybackState::Playing,
            presentation_suspended: false,
            presentation_unloaded: false,
            audio_suppressed: false,
            audio_gain: crate::engine::AudioGain::UNITY,
            quality_throttle: BTreeSet::new(),
            label_locales: vec![FALLBACK_LOCALE.to_owned()],
            suspended_displays: BTreeSet::new(),
            renderer_counters_enabled: false,
            held_wallpapers: BTreeSet::new(),
            selected_wallpaper_id: None,
            active_wallpaper_ids: Vec::new(),
            errors: Vec::new(),
            library: Vec::new(),
            library_scanned: false,
            // Nothing is saved or staged yet, and no project has been read:
            // the maps fill in when the library is scanned and as the user
            // opens wallpapers.
            app_config: AppConfig::default(),
            wallpaper_configs: BTreeMap::new(),
            project_models: BTreeMap::new(),
            // Drafts exist only while an editor holds a wallpaper, and the
            // settings rows are filled by the first display refresh. Until
            // then a display operation has no cached row to fall back on.
            wallpaper_drafts: BTreeMap::new(),
            display_settings: BTreeMap::new(),
            // External power until the first sample says otherwise, so the
            // battery policy has nothing to act on at startup.
            // The startup sample sets the flag below when it arrives.
            power_source: crate::power::PowerSource::External,
            startup_power_sample_received: false,
            // The policy has paused nothing yet, and the user has not
            // overridden it. Both flags matter only while on battery
            // and are cleared again on external power.
            auto_paused_for_battery: false,
            battery_pause_suppressed: false,
            // No frame has been presented and no pause is waiting for one.
            // Starting on battery with the pause mode sets the pending flag
            // later, once the startup sample has said where the power comes from.
            initial_frame_ready: false,
            pending_battery_pause_after_initial_frame: false,
            // `from_app_config` sets it from the saved pause.
            pending_user_pause_after_initial_frame: false,
            user_pause_unsaved: false,
            // Every kind of wallpaper is listed until the saved filter, which
            // `from_app_config` applies, says otherwise.
            // A fresh state therefore hides nothing.
            filter_scene: true,
            filter_video: true,
            filter_webpage: true,
            filter_unknown: true,
            web_audio_subscribers: BTreeMap::new(),
            lock_screen_audio_active: false,
            lut_catalog: None,
            scene_traits: crate::engine::scene_traits::SceneTraitsCache::default(),
        }
    }
}

impl BridgeActorState {
    #[allow(clippy::single_call_fn)]
    pub fn from_app_config(mut app_config: AppConfig) -> Self {
        let active_wallpaper_ids = state_values::configured_ids(&app_config);
        // A saved pause with nothing assigned has nothing to hold still, and must
        // not freeze the first wallpaper the user applies later on.
        if active_wallpaper_ids.is_empty() {
            app_config.general.paused = false;
        }
        Self {
            filter_scene: app_config.ui.filter.scene,
            filter_video: app_config.ui.filter.video,
            filter_webpage: app_config.ui.filter.web,
            filter_unknown: app_config.ui.filter.unknown,
            selected_wallpaper_id: app_config.general.last_selected_wallpaper.clone(),
            pending_user_pause_after_initial_frame: app_config.general.paused,
            active_wallpaper_ids,
            app_config,
            ..Self::default()
        }
    }

    /// Records the power source the first sample reported. On battery with the
    /// pause mode and no frame up yet, the pause waits for the first frame.
    pub fn apply_startup_power_source(&mut self, source: crate::power::PowerSource) {
        use crate::{config::BatteryModeCfg, power::PowerSource};
        let pause_policy = matches!(self.app_config.power.on_battery, BatteryModeCfg::Pause);
        let on_battery = matches!(source, PowerSource::Battery);
        self.power_source = source;
        self.startup_power_sample_received = true;
        self.pending_battery_pause_after_initial_frame =
            on_battery && pause_policy && !self.initial_frame_ready;
    }

    pub fn filter_enabled(&self, kind: BridgeWallpaperKind) -> bool {
        use BridgeWallpaperKind as Kind;
        match kind {
            Kind::ProjectScene => self.filter_scene,
            Kind::Video => self.filter_video,
            Kind::Webpage => self.filter_webpage,
            Kind::Unknown => self.filter_unknown,
        }
    }

    pub fn ensure_wallpaper_exists(&self, wallpaper_id: &str) -> Result<(), BridgeError> {
        state_values::ensure_present(&self.library, wallpaper_id)
    }

    /// The documents of a scene wallpaper's pending property edits, or `None`
    /// for a wallpaper whose scenes take none: a video, a web page, and one
    /// whose project is not loaded, none of which a property document reaches.
    ///
    /// `pending` is made to the draft for these documents alone (see
    /// [`WallpaperOptionsDraft::with_edits`]), and is not looked at for a
    /// wallpaper with no documents.
    ///
    /// # Errors
    ///
    /// Returns an error when the wallpaper id is unknown or a pending value is
    /// not one its property accepts.
    pub fn pending_property_documents(
        &self,
        wallpaper_id: &str,
        pending: Vec<BridgePropertyEdit>,
    ) -> Result<Option<drafts::PropertyDocuments>, BridgeError> {
        self.ensure_wallpaper_exists(wallpaper_id)?;
        let Some(model) = self
            .project_models
            .get(wallpaper_id)
            .filter(|model| model.project_type == WallpaperProjectType::Scene)
        else {
            return Ok(None);
        };
        let edits = model.checked_edits(pending)?;
        Ok(Some(match self.wallpaper_drafts.get(wallpaper_id) {
            Some(draft) => draft.with_edits(model, &edits).property_documents(model),
            // Nothing was edited, so the draft that would be made is the saved
            // configuration twice.
            None => {
                let saved = self
                    .wallpaper_configs
                    .get(wallpaper_id)
                    .cloned()
                    .unwrap_or_else(|| WallpaperConfig::new_for(wallpaper_id, "scene"));
                WallpaperOptionsDraft::from_committed(saved)
                    .with_edits(model, &edits)
                    .property_documents(model)
            }
        }))
    }

    /// The kind of an installed wallpaper.
    ///
    /// # Errors
    ///
    /// Returns an error when the wallpaper id is unknown.
    pub fn wallpaper_kind(&self, wallpaper_id: &str) -> Result<BridgeWallpaperKind, BridgeError> {
        self.library
            .iter()
            .find(|entry| entry.id == wallpaper_id)
            .map(|entry| entry.kind)
            .ok_or_else(|| BridgeError::invalid_input(format!("unknown wallpaper id {wallpaper_id}")))
    }

    /// The image filters as last read; none before the first read.
    #[must_use]
    pub fn image_filters(&self) -> &[String] {
        self.lut_catalog.as_ref().map_or(&[], |catalog| catalog.names())
    }

    /// `pending` checked as edits of the per-wallpaper options of
    /// `wallpaper_id` (see [`super::engine_options::check_edit`]).
    ///
    /// # Errors
    ///
    /// Returns an error when the wallpaper id is unknown or an entry is refused.
    pub fn checked_engine_edits(
        &self,
        wallpaper_id: &str,
        pending: Vec<crate::api::BridgeEngineOptionEdit>,
    ) -> Result<Vec<(crate::config::EngineOptionId, crate::project::PropertyValue)>, BridgeError> {
        let kind = self.wallpaper_kind(wallpaper_id)?;
        if pending.is_empty() {
            return Ok(Vec::new());
        }
        super::engine_options::check_edits(
            kind,
            self.scene_traits.get(wallpaper_id),
            self.image_filters(),
            pending,
        )
    }

    /// The per-wallpaper options a scene of `wallpaper_id` is shown while it
    /// is being edited, with `pending` made to the draft for this answer alone,
    /// and the saved ones.
    ///
    /// # Errors
    ///
    /// Returns an error when the wallpaper id is unknown or a pending value is
    /// refused.
    pub fn pending_engine_options(
        &self,
        wallpaper_id: &str,
        pending: Vec<crate::api::BridgeEngineOptionEdit>,
    ) -> Result<(crate::config::EngineOptionsCfg, crate::config::EngineOptionsCfg), BridgeError> {
        let edits = self.checked_engine_edits(wallpaper_id, pending)?;
        let authored = self.project_models.get(wallpaper_id)
            .and_then(|model| model.engine_option_defaults.as_deref());
        let draft = self.wallpaper_draft(wallpaper_id)?.with_engine_edits(&edits, authored);
        Ok((
            draft.current().effective_engine_options(authored).into_owned(),
            draft.committed().effective_engine_options(authored).into_owned(),
        ))
    }

    pub fn project_model(&self, wallpaper_id: &str) -> Result<&ProjectModel, BridgeError> {
        state_values::model_for(&self.library, &self.project_models, wallpaper_id)
    }

    pub fn wallpaper_draft(
        &self,
        wallpaper_id: &str,
    ) -> Result<WallpaperOptionsDraft, BridgeError> {
        state_values::draft_for(
            &self.library,
            &self.app_config,
            &self.wallpaper_configs,
            &self.wallpaper_drafts,
            wallpaper_id,
        )
    }

    pub fn prepare_apply(
        &self,
        wallpaper_id: &str,
        primary_identity_selector: Option<&SerializedSelector>,
        user_initiated: bool,
    ) -> Result<PreparedApply, BridgeError> {
        state_values::prepare_apply(
            &self.library,
            &self.app_config,
            &self.wallpaper_configs,
            &self.wallpaper_drafts,
            wallpaper_id,
            primary_identity_selector,
            user_initiated,
        )
    }

    pub fn publish_apply(
        &mut self,
        wallpaper_id: String,
        prepared: PreparedApply,
        active_from_config: bool,
    ) -> Result<(), BridgeError> {
        let (app_config, wallpaper_configs, draft) =
            prepared.into_publication(&self.library, &wallpaper_id)?;
        self.app_config = app_config;
        self.wallpaper_configs = wallpaper_configs;
        if active_from_config {
            self.refresh_active_ids();
        }
        self.wallpaper_drafts.insert(wallpaper_id, draft);
        Ok(())
    }

    pub fn refresh_active_ids(&mut self) {
        self.active_wallpaper_ids = state_values::configured_ids(&self.app_config);
    }

    /// Active ids are the engine-rendered scenes plus every configured web
    /// wallpaper, which the host renders outside the scene engine.
    pub fn set_active_ids_from_scenes(&mut self, scenes: &[SceneDesc]) {
        // An unload reconcile hands in an empty scene list so windows close.
        // That must not wipe the panel's active marks; the assignments are
        // still configured.
        if self.presentation_unloaded && scenes.is_empty() {
            return;
        }
        let configured_ids = state_values::configured_ids(&self.app_config);
        self.active_wallpaper_ids = state_values::active_ids_from_scenes(
            scenes.iter().map(|scene| scene.scene_path.as_str()),
            configured_ids
                .iter()
                .filter(|id| self.is_web_wallpaper(id))
                .map(String::as_str),
        );
    }

    pub fn is_web_wallpaper(&self, wallpaper_id: &str) -> bool {
        self.project_models
            .get(wallpaper_id)
            .is_some_and(|model| model.project_type == WallpaperProjectType::Web)
    }

    /// Project models for the wallpapers `app_config` assigns to displays;
    /// the subset reconciliation needs to route web projects away from the
    /// scene engine.
    pub fn configured_project_models(
        &self,
        app_config: &AppConfig,
    ) -> BTreeMap<String, ProjectModel> {
        app_config
            .monitors
            .iter()
            .filter_map(|monitor| monitor.wallpaper.as_deref())
            .filter_map(|id| {
                self.project_models
                    .get(id)
                    .map(|model| (id.to_string(), model.clone()))
            })
            .collect()
    }

    pub fn wallpaper_draft_mut(
        &mut self,
        wallpaper_id: &str,
    ) -> Result<&mut WallpaperOptionsDraft, BridgeError> {
        state_values::draft_for_mut(
            &self.library,
            &self.app_config,
            &self.wallpaper_configs,
            &mut self.wallpaper_drafts,
            wallpaper_id,
        )
    }

    /// Displays showing `wallpaper_id` as their own wallpaper. A mirror keeps
    /// whatever wallpaper it had before it started mirroring, but it shows its
    /// source instead; counting it here would let the next Apply of that
    /// wallpaper quietly turn the mirror back into an independent display.
    pub fn enabled_selectors(&self, wallpaper_id: &str) -> Vec<SerializedSelector> {
        state_values::enabled_selectors(&self.app_config, wallpaper_id)
    }

    pub fn configured_ids(&self) -> Vec<String> {
        state_values::configured_ids(&self.app_config)
    }

    /// The held wallpapers a display is assigned to, sorted. A hold on a
    /// wallpaper nothing shows is not worth a notice; it comes back the moment
    /// the wallpaper is assigned again.
    #[must_use]
    pub fn held_assigned_ids(&self) -> Vec<String> {
        let assigned = self.configured_ids();
        self.held_wallpapers
            .iter()
            .filter(|id| assigned.contains(id))
            .cloned()
            .collect()
    }

    /// The installed wallpapers, once a scan has established them; `None`
    /// before that, when nothing is known to be missing.
    #[must_use]
    pub fn scanned_library(&self) -> Option<&[BridgeWallpaperEntry]> {
        self.library_scanned.then_some(self.library.as_slice())
    }

    pub fn replace_library(&mut self, library: Vec<BridgeWallpaperEntry>) {
        self.library = library;
        state_values::clear_missing_selection(
            &self.library,
            &mut self.selected_wallpaper_id,
            &mut self.app_config,
        );
    }

    pub fn rebase_drafts(&mut self) {
        state_values::rebase_existing_drafts(&self.app_config, &mut self.wallpaper_drafts);
    }

}

impl BridgeActorState {
    /// Which reasons for the reduced-quality profile hold right now: the
    /// battery mode the user saved while the Mac is on battery, and the
    /// causes the host asked for.
    pub(super) fn quality_in_force(&self) -> QualityInForce {
        self.quality_in_force_for_app(&self.app_config)
    }

    pub(super) fn quality_in_force_for_app(&self, app_config: &AppConfig) -> QualityInForce {
        QualityInForce {
            battery_profile: app_config.power.on_battery
                == crate::config::BatteryModeCfg::ReducedQuality
                && self.power_source == crate::power::PowerSource::Battery,
            throttled: !self.quality_throttle.is_empty(),
        }
    }

    /// The frame-rate ceiling in force, shared by routing and snapshots so
    /// native admission keys use the same one: the global cap, the reduced
    /// quality profile's rate while the battery mode or a throttle holds it,
    /// or the stricter of the two. It only ever lowers what the user chose.
    pub(super) fn active_target_fps_cap(&self) -> Option<u32> {
        self.active_target_fps_cap_for_app(&self.app_config)
    }

    pub(super) fn active_target_fps_cap_for_app(&self, app_config: &AppConfig) -> Option<u32> {
        let quality = &app_config.quality;
        let global = quality.frame_rate_cap.map(|cap| cap.max(1));
        let in_force = self.quality_in_force_for_app(app_config);
        let profile = (in_force.battery_profile || in_force.throttled)
            .then(|| quality.battery.target_fps.max(1));
        match (global, profile) {
            (Some(global), Some(profile)) => Some(global.min(profile)),
            (Some(global), None) => Some(global),
            (None, Some(profile)) => Some(profile),
            (None, None) => None,
        }
    }

    /// What plays on top of every saved rate, mute and volume now: the
    /// frame-rate ceiling in force, the transient mute and the transient gain.
    pub(super) fn live_overlay(&self) -> crate::engine::LiveOverlay {
        crate::engine::LiveOverlay {
            fps_cap: self.active_target_fps_cap(),
            audio_suppressed: self.audio_suppressed,
            audio_gain: self.audio_gain,
        }
    }
}
