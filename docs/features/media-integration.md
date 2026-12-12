# Music information in wallpapers

**Media integration** is on by default for scene and web wallpapers, sharing
the system's current song title, artist, album, artwork and available timeline.
Turn it off in a wallpaper's inspector to stop sharing; saved on/off choices are
preserved. Configurations without a saved choice, new ones and older files alike,
use the enabled default (`MEDIA_INTEGRATION_DEFAULT` in the bridge's `config`
module). The renderer's own scene default stays off, and previews and the lock
screen never take part.
The wallpaper must contain its own music display; this setting does not add an
overlay to arbitrary wallpapers.

The source is macOS Now Playing. Spotify, Apple Music, browsers and local media
players can supply data through it. An MP3 is supported through the application
playing it, provided that application publishes Now Playing information. Only
the current system player is reported, not every audible tab or application.
Missing metadata or artwork is not invented. Changing to a track without a
cover, stopping playback, or disabling integration clears the previous data.
This feature does not capture audio and does not control playback; audio
reactivity is a separate setting, see [Audio response](audio-response.md).

## Sources and lifetime

`DesktopMediaSession` owns one `SystemMediaProvider` and fans events out to
every desktop consumer that has the setting on. Web wallpapers attach through
`WebWallpaperHost`; scene wallpapers attach through `SceneMediaSink`. Neither
constructs a second player subscription. A listener with nothing to feed drops
events: `SceneMediaSink` copies no cover, encodes no JSON and makes no bridge
call for scenes that are paused or suspended, and its deliveries are chained so a
slow cover is never overtaken by the one that replaced it.

**Providers.** The primary provider is `AdapterSystemMediaProvider`. It runs the
pinned BSD-3-Clause `ThirdParty/mediaremote-adapter` stream through `/usr/bin/perl`;
Xcode builds and embeds `MediaRemoteAdapter.framework` without linking it into
the application, and the Perl entry point loads it in its own process. This
accommodates the private MediaRemote interface's restrictions on direct application
access since macOS 15.4. It is still a private interface and future OS changes can
make it unavailable. The app does not invoke the adapter's playback commands or its
test client, which would create a synthetic system Now Playing session.

If the adapter has not answered two seconds after it starts, whether it is silent or
its helper failed, and only then, `FallbackSystemMediaProvider` asks the
music players that are **already running**. Membership is decided from
`NSWorkspace.runningApplications` by bundle identifier (`com.apple.Music`,
`com.spotify.client`): an Apple Event sent to an application that is not running
launches it, and a wallpaper must never start the user's music player. The first
running player with a loaded track wins, and the first query to it can prompt macOS
Automation permission. The app declares `NSAppleEventsUsageDescription`; without it
macOS refuses every Apple Event before the Automation prompt can appear. If the
fallback player exits or neither player reports a readable track, the title, cover,
playback, timeline and transport target are withdrawn together; late artwork from
the previous subscription is ignored, and a recovered player is read afresh. The
fallback asks once a second while Music or Spotify is running. When neither is
running it keeps no timer and does not repeatedly enumerate applications. Workspace
launch/exit notifications refresh the supported-player list immediately, restore the
same polling cadence on launch, and retire pending queries and covers on exit. Other
applications' notifications do not trigger player queries. The last consumer leaving
removes both the timer and the workspace observers; callbacks from that subscription
cannot restart work after a later subscription begins.
`NSAppleScriptNowPlayingRunner` compiles each script (a
player's state query, Music's cover query, a transport command) once on its private
serial queue and runs the compiled script again, rather than parsing it and loading
the player's scripting terminology on every question. A script that fails to compile
is compiled again next time.

**Stream rules.** The stream runs only while a host has consumers. Complete JSON
snapshots are decoded with an 8 MiB pending-input bound, artwork is downscaled to
256 pixels, track changes clear stale covers, canceled subscriptions ignore late
messages, and a failed helper stops without an automatic restart loop (toggle
integration off and on to retry). A playing timeline is interpolated from the
reported position, timestamp and playback rate, bounded by duration. The adapter
provider skips base64 decoding and the `MediaArtwork` lookup for a repeated
`artworkData` string, but every complete message still updates properties, playback
and timeline; failed input is never cached, and the cache is released when the last
consumer leaves or the stream fails.

A missed track-change notification can otherwise leave the first song displayed
forever. When a finite playing timeline is more than two seconds past its reported
end, the provider uses its existing timeline tick to request one complete `get`
snapshot from the same bundled adapter. Normal playback still uses notifications;
there is no additional periodic metadata poll. An unchanged, malformed or failed
snapshot gets at most one retry, at least five seconds later. Repeated stale stream
messages do not reset that budget. A new item, or a reported timeline restart before
the end, permits recovery at its next boundary. Paused sessions, unknown durations
and subscriptions without consumers do no recovery work. New stream messages and
subscription changes invalidate outstanding snapshots, so an old query cannot
restore the previous song. The short-lived reader is limited to 8 MiB and three
seconds; cancellation or timeout terminates and reaps it without disturbing the
long-lived stream. A successful empty snapshot withdraws the old song and cover.

**The setting starts a source; presenting keeps it running.**
`WallpaperBridge.systemMediaScenes()` names the applied desktop Scenes that
have the setting on **and** are actually presenting, with each handle's current
renderer load ID; the host starts and stops its provider from that answer plus web
consumers. A machine where every wallpaper has
the setting off never loads the adapter, never sends an Apple Event and is never
asked for Automation permission. Pausing playback, a battery or power-policy suspend,
a global presentation suspend and a single occluded display each remove their scenes
from that answer, which releases the adapter process, its timeline ticker and every
fan-out once nothing visible is left (a web wallpaper still on screen keeps its own
vote). The last state is kept, not queued: resuming replays the current state once.
`systemMediaConsentHandles()` is the separate question of what the user permitted
and does not shrink when playback stops; an incoming `engine.openUserShortcut` is
judged against it, because a button press must be refused for want of permission,
never for want of presentation. A scene the host has not fed yet (a replacement
wallpaper, a newly lit display, a rebuild) is replayed the current state instead of
waiting for the track to change. Display handles survive renderer replacement, so
the sink compares the process-unique load ID as well as the handle. A new renderer
on an existing handle receives the title, artwork and playback state again at the
next host reconciliation; an unchanged renderer receives no extra replay. Apply,
snapshots and explicit presentation changes trigger reconciliation. Automatic surface
recovery without a snapshot still waits for the next such trigger. Parked scenes do
not consume media.

The lock-screen extension does not load the provider or adapter. Lock-screen scenes
force the setting off after apply, even if the stored desktop config has it on.

## Scene wallpapers

A Scene wallpaper gets events when it is applied to a display and its own setting
is on. `SceneMediaSink` forwards SceneScript `mediaStatusChanged`,
`mediaPropertiesChanged`, `mediaPlaybackChanged`, `mediaTimelineChanged` and
`mediaThumbnailChanged`. JSON is forwarded verbatim so `subTitle`, `albumArtist`,
`genres` and `contentType` are not dropped.
`MediaPlaybackEvent.PLAYBACK_STOPPED` / `PLAYING` / `PAUSED` are 0 / 1 / 2, as in
Wallpaper Engine, and `event.state` carries the same numbers: scripts compare it
with those literals as often as with the names, so a host that sends another
numbering makes a paused player look like a playing one. The Swift codec
(`SystemMediaEventCodec.sceneScriptPlaybackState`) and the Rust bridge's typed
path (`MediaPlaybackState`, which serializes those numbers) both send them; the
bridge's own input, `BridgeMediaSnapshot.playback_state`, keeps the host's
numbering (playing 0, paused 1, stopped 2) and is mapped to the states by name.
Color arrays are exposed as `Vec3` (`.x` / `.y` / `.z`). Artwork is uploaded as RGBA
before `mediaThumbnailChanged` so `$mediaThumbnail` is valid when the script reads
it.

**No player.** A scene hears a media event only when a player reports one, as in
Wallpaper Engine, which dispatches media events only as its media integration queues
them (`sub_140171440`). With the setting off, or with no player running, no event
arrives at all, and a widget keeps the state its `init` left it in: 3662790108's time
readout shows "0:00 / 0:00", and a widget authored visible that hides itself on
`PLAYBACK_STOPPED` stays visible until a player says it stopped.

**Covers.** A new cover is pixels, not a new scene: `PublishSystemMediaArtwork`
replaces the image behind `$mediaThumbnail` and moves the outgoing one to
`$mediaPreviousThumbnail`, which is what a wallpaper cross-fades from. The
renderer notices the version move and swaps the texture on its next frame (Metal
from `refreshRuntimeImages`) without
rebuilding the render graph, so a track change does not idle the GPU or reopen
videos. Both names are 1×1 transparent before any track, so a layer that binds
either always has an image. A slot whose author also left a texture in it (a cover
layer's default art, or another layer's composite that draws it) shows that texture
instead of the transparent texel until a cover is published, and again after the
explicit clear, as Wallpaper Engine does; a slot with nothing authored in it stays
transparent
([scene rendering](scene-rendering.md)); when that texture is another layer's
composite, the slot keeps sampling it until the first cover and again after the clear,
the previous-cover slot until a track has a predecessor, and the cover it shows is
clamped whatever the composite's own sampling is. Publishing a cover byte-identical to the
one showing does nothing, not even a frame request, which makes replays to new
scenes free and stops a wallpaper cross-fading a cover into itself. A recreated
renderer receives the current snapshot again.

The native artwork protocol represents absence as width 0, height 0 and an empty
byte payload. This explicit clear survives bridge validation, pending scene creation
and renderer replay, then publishes transparent 1×1 images to both texture names;
other empty dimensions or inconsistent RGBA byte counts are rejected, and repeated
clears do not wake an unchanged scene.

**Transport buttons.** A wallpaper's own buttons call `engine.openUserShortcut`
with the name of one of its `usershortcut` properties. The engine resolves that
property against the wallpaper's own declarations (naming another throws) and
reports the request with the property's **value**, which is the user's choice. The
property reaches the panel as a picker offering no action, play / pause, next track
and previous track.

Authors ship these empty, because Wallpaper Engine has the user bind them in its own
editor. So that buttons are not dead until the user finds the picker, an unbound
shortcut starts on the action its own name states: `playpausebutton`,
`nextsongbutton` and `previoussongbutton` begin bound to play / pause, next and
previous (`media:playpause`, `media:next`, `media:previous`), and a name that says
nothing stays unbound. This is a starting value only: the user's choice is stored as
an override and always wins, including choosing no action, and dispatch carries the
**value**, never the name, so rebinding a button really rebinds it. Because the scene
engine parses the project file itself, the host-supplied default is included in the
scene's property overrides even when the user has none, with the user's overrides
applied on top.

A button's release is delivered to whatever took its press, wherever the cursor has
since gone, instead of being hit-tested again: these buttons scale down while held
and restore from `cursorUp`, so re-testing the layer would lose the release for
exactly the buttons that need it. Anything that did not take the press still has to
be under the cursor to hear a release, and a scene-wide script with no layer of its
own still hears one from anywhere.

`WallpaperBridge.next_user_shortcut` long-polls for presses and drops any from a
wallpaper the user has not consented to media integration for. The wait belongs to
`SceneMediaSink`, which already holds the one live session, so the command goes to
whichever provider is actually answering. Each hop of a press is logged.

To render a media wallpaper without a system media source or Automation permission,
feed the offscreen probe synthetic events; the variables (`WE_TEST_MEDIA_EVENTS`,
`WE_TEST_MEDIA_ARTWORK`) are in renderer testing.

## Web wallpapers

Web delivery uses listeners on `window`, PNG data-URL artwork, and the constants
under `window.wallpaperMediaIntegration`. The status listener reports the user's own
setting, not the system's capability: with the setting on and no provider available,
status stays `enabled: true` while properties are empty, playback is
`PLAYBACK_STOPPED`, and the timeline listener does not fire at all. The listener
contract is in [Web wallpapers](web-wallpapers.md#host-protocol).

## Lock screen and screen saver

Scene and Web wallpapers shown on an active, unpaused [lock screen or screen saver](lock-screen.md#audio-media-cursor-and-the-enabled-state)
follow each wallpaper's own media-integration setting. Previews, unlocked desktop
settle surfaces and plain videos never receive media updates, and `usershortcut`
transport buttons do not trigger there because clicks and keyboard input remain
disabled in lock-screen and screen-saver extensions.

The sandboxed extension never touches MediaRemote or AppleScript directly: while an
eligible surface is presenting, the extension publishes `live-demand.json` in
`LockScreenExchange/` and the main app's `LockScreenLiveFeedCoordinator` keeps the
shared `DesktopMediaSession` alive even while desktop presentation is suspended.
`media-state.json` (plus `media-artwork.rgba` and `media-artwork.png` when cover art
changes) is written only on track, playback, artwork or seek changes; while playing,
the extension interpolates playback time locally at 1 Hz so ordinary progress writes
nothing to disk. Display sleep, system sleep, user pause, unlock, disabling the
native provider, extension exit or app shutdown immediately stop consumption and
delete the exchange media files.

## Verification

The provider, fallback, artwork and sink tests run against fake streams and injected
script results (see *SystemMedia* in coverage); Rust bridge
tests cover consent, disabling and clearing, invalid states, nonfinite times and
artwork bounds, and `tests::media_integration_default` the default (a new
configuration, an older file without the field, saved choices kept, web pages, a
scene that receives events with no setup step, previews left out, and lock-screen
scenes/web wallpapers inheriting the saved choice while plain videos stay off);
`LockScreenLiveFeedTests` and `ScreenSaverWebSurfaceTests` cover exchange snapshots,
timeline interpolation, zero-disk-write tick suppression, sleep/exit teardown and web
surface media delivery; `scenescript_media_event_smoke` and `media_thumbnail_texture_smoke`
exercise script delivery and runtime textures without a real player. Live Spotify,
Apple Music, browser, local-player and real macOS lock-screen/screen-saver integration
requires an explicit desktop run: passing the simulated tests is not proof that a
particular player or OS version publishes all fields.
