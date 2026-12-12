# Lock screen and screen saver (experimental)

The app can animate the macOS lock screen and use a library wallpaper as the
screen saver. Each can follow the desktop or use its own saved library choice.
Both switches are off by default and require macOS 26 or later. The
file exchange between the app and the sandboxed extension is specified in
[architecture](../architecture.md); this document describes
what the user gets and the rules that keep the two native modes consistent.

## Enabling it

Apply a scene, video, web or still wallpaper to a display, then enable **Settings → Desktop & Lock Screen →
Animate lock screen**, or the same switch on the welcome guide's Preferences page
(it applies at once there too; the page's **Skip** turns it back to what it was
when the guide opened, while the guide's **Skip setup** keeps it as set). A status row next to the Settings switch reports the
current state, and a **Retry** action appears when activation failed. While the app applies a
switch, source change or Retry, both modes' controls wait. Background checks leave the
switches, source pickers and Quick Settings tiles available. If macOS releases the renderer,
the rows keep their committed status while it reloads and still report a real failure.

The **Lock screen wallpaper** and **Screen saver wallpaper** controls below their
switches default to **Same as desktop**. Choose an installed wallpaper or a
[saved playlist](playlists.md) to use it for that mode without applying it to the
desktop, or turn on **Different lock screen per display** / **Different screen saver
per display** to assign an independent wallpaper, saved playlist or **Same as desktop**
choice to each connected display (keyed by its stable display UUID, so disconnected
monitors keep their saved choice without affecting active displays). Choices survive
disabling the switch, restarting the app, and [local backup and restore](backup-restore.md);
**Same as desktop** returns to following each display's applied wallpaper. An unavailable
wallpaper or deleted saved playlist remains visible and reports an error rather than
silently switching to a different wallpaper. If a selected source cannot be exported,
only its native mode is restored to the previous system choice. The other mode keeps
running and refreshing; Retry rechecks the unavailable source without forgetting its
saved choice.

When a **Saved Playlist** is bound to the lock screen or screen saver (either for all
displays or for an individual display), routine 2-second monitor checks keep the current
wallpaper stable. Rotation happens in the main app at low priority (`.utility`) after a
brief settle debounce following `com.apple.screenIsUnlocked` (for bound lock-screen
playlists) and `com.apple.screensaver.didstop` (for bound screen-saver playlists),
coalescing rapid notifications so `LockScreenExchange` publishing never stalls unlock.
Animated lock screen remains mutually exclusive with Space-based desktop wallpaper
choices and keeps the macOS 26+ gate and `renderScale`-only pass-through (never passing
`Display` 2D scene resolution to `Extension/`).

An independent screen saver works on enabled, non-mirrored displays even when no
WallpaperMachine wallpaper is applied, so macOS can keep a still desktop picture
while a video plays as the saver. Animated lock screens still require an applied
desktop wallpaper: macOS hosts them through its Desktop provider. Their separate
choice is used while locked, and the applied desktop wallpaper is used while
unlocked, including Mission Control. The app does not change desktop assignments.

### How the surface behaves

This uses a sandboxed native wallpaper extension (the [`Extension/`](../../Extension)
ExtensionKit target) rather than drawing an ordinary app window over the login UI.
While it is active the native desktop remains a still frame, while the existing
desktop renderer keeps playing. That still frame is what Mission Control shows, so
an unlocked lock-screen surface keeps animating for 15 seconds after its first
frame (`WallpaperPresentationAuthority.desktopSettleBudget`) rather than holding an
intro's opening (often black) or a setting before it has faded in. A new wallpaper
or changed setting replaces the renderer and settles again; the periodic Mission
Control update in Settings does not apply in this mode. Nor does the Settings switch
for using the wallpaper as the macOS desktop picture, which stays locked while the
lock screen is requested ([desktop picture](desktop-picture.md#leaving-macoss-own-wallpaper-alone)).

Once settled, the surface pauses its renderer while retaining scene state, textures
and device allocations, and reads the held frame back. That frame is committed
beneath the nonopaque Metal layer (no implicit animation) before readiness is
acknowledged, so there are real wallpaper pixels when a drawable is not yet
available or is reclaimed across sleep; later drawables cover it without a timed
fade. Scene replacement keeps this backing until a new frame arrives; clearing the
configuration or failing to start the replacement drops it. Display sleep and host
suspension pause rather than unload; locking or waking resumes the same renderer
once the display is awake, the host is active and user/power policy permits
playback. This costs more resident memory than showing a static poster, but nothing
renders continuously while paused, and resolution, frame rate and effects are
unchanged. A newly acquired surface or a changed wallpaper still needs an initial
load, macOS can show its own cached snapshot before it presents the extension, and
real lock/wake timing is OS-controlled. When the desktop, lock screen and saver
use different wallpapers, a presentation change replaces the surface's renderer
with the appropriate wallpaper; it does not keep three renderers running. The
replacement needs its own first frame. Idle presentation selects the screen saver
even when the login session is also locked, and unlocking returns to desktop
content.

An existing surface does not prepare a different source while its display sleeps,
its login session is off-console, the host suspends it, or it has no presentation
consumer. It keeps the current renderer paused and selects the latest source when
presentation resumes, rather than loading every intermediate choice. A host's
pending acquire still needs its first frame: its reply survives source replacement
and is completed once for the current renderer. Removing the configuration or a
display's source clears the surface and cancels pending acquires immediately.

Whether the display is asleep, whether the session is locked and whether it is on the
console are read from the system each time a surface decides, not remembered from a
notification. A surface asks about its own display, so one monitor sleeping does not pause
the surface on another, and a surface acquired while the displays sleep pauses as soon as
its first frame exists. A session that fast user switching moved off the screens
(`kCGSessionOnConsoleKey` false; a missing key counts as on the console) has no lock
screen, screen saver or desktop picture on any of them, so its surfaces pause even when the
session also reads as locked, and play again once it is back. Display sleep and wake,
system sleep and wake, lock, unlock, a session switched away or back and the wallpaper
service's wake notice only start a re-check: at once, and again 0.25, 0.75 and 2
seconds later, because displays, the session and the video decoder do not all come
back at the same moment. A notification that arrives early, late or not at all
therefore cannot leave a surface paused or rendering for good. A newer event replaces
the checks still pending, and a surface whose state did not change does nothing.

### Where the picture sits

A scene or video sits on the lock screen and as the screen saver where it sits on the
desktop: the display's position decides how the room a Fit, Original size or small
Scale factor leaves, or the overflow of Fill or a large one, is divided (see [scene
rendering](scene-rendering.md)). Under Fit with blurred backdrop (scaling mode 4 in
`configuration.json`) and Fill with blurred backdrop (scaling mode 5), the extension
draws scenes through the scene engine and fills any room around the picture with the
blurred copy; plain videos played natively keep black bars (an extension that predates a
mode refuses the configuration as invalid, and both ship in one app). The app publishes it with each scene in
`configuration.json` as an optional `framing` (`panX` and `panY`, fractions from 0 to
1). A file without it, such as one an older app wrote, reads as centred, and a copy of
the extension that predates the key ignores it and draws the picture centred; the
configuration version is unchanged. The extension reads the position, like the scaling
mode, when it builds a renderer, so moving the picture publishes a new revision and
replaces the renderer instead of updating the running one: the held frame stays
beneath it until the new one arrives, and it takes a moment longer than on the desktop.
The steps shown on the desktop while a Position slider is being dragged are not
published; the lock screen follows the release.
A position outside 0 to 1 is refused with the usual invalid-playback-configuration
error rather than drawn somewhere else. Web wallpapers fill their page and carry no
position, and a display that mirrors another is published centred, as on the desktop.

### Scene renderer

The extension draws scenes with Native Metal, the only scene renderer (see [scene
rendering](scene-rendering.md#scene-renderer)), so a scene costs the lock screen what it
costs the desktop. There is nothing to configure: the app no longer publishes a renderer
choice, and a `sceneRenderer` key in a configuration an older app wrote is read past, whatever
it names. After the first frame the extension logs `Backend display=… drew=native Metal`.

With **Same as desktop**, a scene can keep a choice made by clicking the wallpaper.
When the lock screen or screen saver starts showing the scene, it asks the running
desktop scene on that display for the visibility and opacity its scripts set on authored
layers. It takes those values once; it doesn't replay clicks, run shortcuts, copy
JavaScript variables, or write the choice into the wallpaper's saved properties.
An independently selected wallpaper starts with its own settings, even if it's the
same library item. If the desktop scene isn't available or is previewing unsaved
edits, the extension continues on its own without waiting for a reply.

A scene the native renderer cannot draw is held, as on the
desktop ([scene rendering](scene-rendering.md#when-native-metal-cannot-draw-a-scene)):
the engine puts no other renderer behind it, and the surface keeps what it shows,
the last frame or, when it has drawn nothing yet, the project's preview picture (a
sublayer of the surface's Metal layer, so it is part of the context WallpaperAgent
hosts). The extension listens to the engine's first-frame and render-failure edges, which
a held scene raises too, instead of waiting out the 30-second first-frame deadline, and
replies that the surface is ready: the lock screen stays on the picture. It logs
`Held display=… stage=<stage> reason=<reason>` once, and writes the failure
into the readiness file as `held`, a note in the extension's own language. It is not an
`error`, which would make the app restore the original wallpaper: the app waits for the
frame as usual, keeps the lock screen on, and appends the note to the lock screen's
status line ("Enabled for 1 display(s) — Native Metal can't draw this wallpaper: …"). A
scene whose frame fails after it drew has nothing to replace, since the surface already
shows the last frame; the extension logs it the same way and the note reaches the app
with the next readiness it waits for. Snapshot requests for a held scene that has drawn
nothing answer with the extension's usual "frame is not ready" error.

### Plain video wallpapers

A plain video plays on the lock screen and as the screen saver with the same players as the
desktop, and with nothing else: the scene engine is never given a video. The app publishes a
video project as `plainVideo` and, when it finds the clip, its file as `nativeVideoFile` (a path
inside the project, only for a regular file that lies in it; a scene, a web page, a missing file
or a configuration an older app wrote has none, and a copy of the extension that predates the
keys ignores them). The extension plays the clip in an AVFoundation layer in its own layer
tree, decoded in hardware. The configuration version is unchanged. An HEVC clip tagged `hev1`
whose sample descriptions carry the parameter sets is staged retagged `hvc1`, the same repair the
desktop plays ([performance](performance.md#hevc-tagged-hev1)): the tag is written on the
project's copy in the exchange folder, never on the library's file, and such a revision has a
fingerprint of its own, so one staged before the repair is not reused.

The players take a clip only where the desktop's do: it is judged by the same
admission rule (`NativeVideoAdmission`, compiled into both targets), which is about the file
alone. The clip plays at its own frame rate whatever rate the lock screen was given, because an
AVFoundation layer cannot be capped. A clip AVFoundation cannot open is tried with the app's own
Matroska reader: a WebM or Matroska file it plays (H.264, HEVC and VP9 in it, and AV1 with
hardware decoding) is played by `LockScreenWebMPlayer`, the desktop's `WebMPlayer` without sound
in the extension's layer tree (the extension logs `Backend display=… drew=WebM video`), with the
same planner and deadline as the AVFoundation layer.

A clip neither player takes (VP8, a damaged or unreadable file, a file the app could not find) is
held, like the desktop's failed video: the surface keeps the frame it shows (nothing, when it
never showed one), the host is told a picture exists so it does not wait out its deadline, and
the extension logs `Held display=… stage=video reason=…` once and puts the same reason, in its
own language, in the readiness the app reads, where it appears as the lock screen's note.
Whether the sandboxed extension can use VideoToolbox's supplemental VP9 decoder has not been
checked on a lock screen; if it cannot, a VP9 clip is held the same way. The same happens if a
player fails after it started, or a resumed player does not advance within four seconds: the
player is stopped and the last frame stays. The attempt, from the decision to the first frame,
has its own 10-second deadline, well inside the 30-second first-frame deadline, so the failure is
reported while the host is still waiting. A held clip is not retried while its scene is
unchanged; a different file, a replaced revision or a new frame rate that replaces the renderer
tries the players again. A failure that arrives before the surface has taken its handler is held
and delivered when it does. A change of the frame rate keeps a player, since the clip does not
follow it; a change of the file replaces it.

The clip is never heard. The player (either one) is built from the video track alone, so no audio is decoded,
no audio output or session is opened, it is muted as well, and it asks neither to keep the display
awake nor to become the system's playing media. The picture is placed by `NativeVideoLayout`, the
rule the desktop's native player and the scene engine share (Fit, Fill, Stretch, Original size,
the scale factor), and, like the desktop's native player, it applies the position the app
publishes as `framing`. The surface pauses the player exactly when it pauses the scene engine,
for the same reasons, and a paused player decodes nothing and keeps its last frame on the layer.
The frame the system asks for in a snapshot, and the one held behind the layer, are read through
an image generator for that one request (for a WebM clip, decoded from one key frame of the file);
nothing is read between requests. The extension reads the
file through the exchange-directory access it already has.

### Display changes

Topology refreshes stage the next complete configuration before
replacing the previous one, so no empty manifest is published between a one-display
and a two-display mapping, and the committed enabled state stays until the new
mapping's first frame is acknowledged (or deactivation rolls a real failure back to
disabled). If Core Graphics temporarily cannot resolve a display the bridge still
names, during wake or a lid change, the committed manifest and native selection stay
untouched and that gap is not an error: while no earlier error is pending, the
status monitor retries the same scene set once the topology settles. While the Mac
is locked or no display is awake, a committed display the bridge no longer names keeps
its lock screen too: Core Graphics lists no sleeping display as active, and an
external display can drop off while it sleeps, so applying that departure would hand
its lock screen back to macOS just before the user wakes it. The first check after
the Mac is unlocked with a display awake applies a departure that is still there. A real earlier
compatibility or restoration error is left in place and the monitor stays stopped
until an explicit retry succeeds. Removing the last wallpaper, disabling both modes,
and shared publication or renderer failure recovery clear the manifest. If macOS
reacquires the same `WallpaperID` on the same display at a different size or scale,
the extension keeps its remote context and backing frame and rebuilds the renderer at
the new pixel size; geometry stays local to that display, a changed aspect ratio can
briefly stretch the old frame, and invalid dimensions are rejected before the
existing renderer is touched. Whether macOS keeps a context after an acquire error is
unverified.

### Audio, media, cursor and the Enabled state

Wallpaper sound output, mouse clicks, scrolling and keyboard input remain disabled in the
lock-screen extension. Active, unpaused **lock-screen** Scene and Web surfaces track hover cursor
motion (`LockScreenPointerTracker`) so scenes react with camera parallax (following each
wallpaper's saved **Mouse parallax** option), shader/light hover effects (`g_PointerPosition`),
particle mouse control points and SceneScript hover events (`cursorMove`, `cursorEnter`,
`cursorLeave`), and web wallpapers receive DOM `pointermove` / `mousemove` / `mouseenter` /
`mouseleave` hover events. Previews, unlocked desktop settle surfaces, screen savers (which macOS
dismisses on mouse movement), paused or held surfaces, sleeping displays and plain videos never
poll the cursor.

Cursor tracking stays entirely inside the extension process (no main-app wakeups, no Accessibility
or Input Monitoring permissions): it reads `CGEvent(source: nil)?.location` (falling back to
`NSEvent.mouseLocation`) and `CGDisplayBounds`, maps into each active lock-screen display in
normalized coordinates, deduplicates stationary coordinates and secondary-display exits, polls at
the active surface frame rate (clamped to 15–60 Hz) while moving, backs off to 80 ms (~12.5 Hz)
after 500 ms without motion, and cancels its timer completely as soon as no lock-screen surface is
eligible. Whether macOS WindowServer continues updating cursor coordinates inside the sandboxed
`com.apple.wallpaper` extension while the lock screen shield is up has not been exercised on a
live locked screen.

Live [media integration](media-integration.md#lock-screen-and-screen-saver)
and [audio response](audio-response.md#what-wallpapers-receive) follow each wallpaper's
own saved settings on active, unpaused lock-screen and screen-saver Scene and Web
surfaces; previews, unlocked desktop settle surfaces and plain videos always keep both
off.

The extension never accesses MediaRemote, AppleScript or CoreAudio itself. While an
unpaused lock-screen or screen-saver surface needs media or reads system audio (detected
for scenes via `owe_scene_wallpaper_set_audio_requirement_callback` and for web pages via
`wallpaperRegisterAudioListener` / `wallpaperRegisterMedia*Listener`), the extension
writes `live-demand.json` and posts `app.wallpapermachine.lock-screen.demand.changed`.
The main app's `LockScreenLiveFeedCoordinator` then keeps the shared `DesktopMediaSession`
and/or CoreAudio tap running even while desktop presentation is suspended:

- **Media:** `media-state.json` (plus `media-artwork.rgba` and `media-artwork.png` on
  artwork changes) is written only on track, playback, artwork or seek changes; the
  extension interpolates playback progress locally at 1 Hz while playing so ordinary
  ticks write nothing to disk. Transport buttons (`usershortcut`) do not trigger because
  clicks and keyboard input remain disabled in lock-screen and screen-saver extensions.
- **Audio spectrum:** all 224 unclamped bands (`64`/`32`/`16` left+right) are written at
  30 Hz into a 4096-byte `mmap` seqlock file (`audio-spectrum.shm`, never `msync`'d) and
  read by the extension into its scene `AudioResponseService` and clamped 128-bin web
  listeners.
- **Power and cleanup:** display sleep, system sleep, user or battery pause, unlock,
  disabling lock screen and screen saver, extension exit or app shutdown immediately drop
  both feeds and delete the transient exchange files.

"Enabled" is not claimed optimistically: it requires the system extension to
acknowledge a rendered frame. Every snapshot refreshes the service, so refreshes
arrive while that frame is awaited; one that interrupts the wait neither claims
Enabled nor publishes the activation again, but waits on for the same revision until
the original deadline (35 seconds), and only a confirmed activation saves the setting
for the next launch. The extension answers macOS only once that frame exists, and
WallpaperAgent abandons an extension that has not answered after about 31 seconds
(observed on macOS 27.2), so a scene must reach its first frame well inside that; see
startup costs.

## Use wallpaper as screen saver

Enable **Settings → Desktop & Lock Screen → Screen saver → Use wallpaper as screen saver**.
With **Same as desktop**, each display follows its applied wallpaper; otherwise
enabled, non-mirrored displays use the chosen library wallpaper. Both use committed properties, including scene,
video, web and still-image/pixiv projects. Committed means saved: a property edit
that the desktop only shows while it is made ([edits on the
desktop](wallpaper-properties.md#showing-edits-on-the-desktop)) reaches the lock screen and
the screen saver with **Apply changes**.

This control owns only the system's **Idle** selection. **Animate lock screen** owns
**Desktop**; either can be enabled or disabled without changing the other's
selection, and the screen saver does not require the lock-screen switch. macOS still
controls idle timing, password requirements and dismissal; the app changes none of
those settings.

### Global overrides

macOS can keep all-displays overrides, including its default
screen saver, which take precedence over individual display choices. Enabling either
mode journals and removes only that mode's global override. A combined global choice
becomes Desktop-only for the screen saver or Idle-only for lock-screen animation;
enabling both removes the global override until restoration.

### Linked default provider

The built-in `default` provider can link desktop and
screen saver into one choice, globally or for a display. The app separates that
choice while either mode is active and preserves the other mode. Disabling, quitting,
or recovering after a crash restores the original linked configuration, including
inherited display settings; later changes made in System Settings are preserved
instead of relinked over. Other linked providers are unsupported and prevent
activation: the app reports the conflict instead of overwriting those choices.

### Complete display overrides

New display overrides, including those inside
Spaces, contain both the Desktop and Idle choices even when only one mode is enabled;
the unselected one comes from the inherited system selection or its restoration
journal. macOS rejects the entire wallpaper store if an `individual` override omits
either field, and a lock-screen-only override with no Idle field prevents the renderer
from starting. Temporary overrides return to inheritance on disable or recovery,
unless a later external choice needs to be kept.

### Selected is not rendering

"Selected" means the native choice was committed, not
that a screen saver has started: macOS may acquire an Idle-only surface only when it
starts the screen saver. A later renderer failure is shown beside the setting, and
restoration preserves choices changed elsewhere. If both modes are requested and the
lock-screen frame acknowledgement times out, only Desktop is restored; the app
publishes a new Idle-only revision and keeps the screen saver selected, also when
restoring saved preferences after an update or relaunch. The lock-screen error stays
visible without turning off a previously saved lock-screen preference. Automatic
updates keep the screen saver's wallpapers and pause state current but do not retry
the failed lock screen; its **Retry** action, or explicitly enabling its switch,
starts a new attempt, and late reports for the abandoned revision cannot overwrite
the screen saver's state. Retry preserves the last committed display mapping, and
turning the screen saver off restores its Idle choice immediately even if a display
UUID is temporarily unavailable during wake.
The published display mapping is kept before first-frame readiness, so disabling
either mode during the initial activation wait also restores its native choice
without waiting for a display UUID to return. A surviving lock-screen selection
keeps its original readiness deadline and is not reported enabled before a frame.
The app remembers the screen saver for the next launch as soon as its native
selection succeeds. A refresh that loses the display UUID while the lock screen
is waiting for its first frame does not lose that choice or confirm the lock screen.
Disabled source fields are removed consistently from the committed and freshly
prepared manifests. Returning display UUIDs or repeated refreshes therefore do not
reload an unchanged surviving mode or restart its unfinished readiness timeout.
A mode given back while a display UUID is still missing, because it was switched off
or its own wallpaper failed to load, is published again once it is switched back on
or its wallpaper loads and the UUID returns, even though the scenes are then the ones
it last showed.

A Desktop selection with no recoverable original is also a lock-screen-only
failure: when Idle can still be selected, the screen saver stays on and keeps
refreshing. The lock-screen row retains the recovery error until its own Retry
action or switch starts another attempt. The app does not replace a wallpaper
manually selected in System Settings merely to enable the lock screen.

Both modes share the publisher and extension. Configuration-loading errors,
unresolved extension conflicts, reported renderer failures, and failed publication or
restoration can roll back both selections.

### Web and still wallpapers

Web and still wallpapers use a live WebKit layer tree, not a recorded video or a
periodic screenshot. Only their staged project and referenced imports are granted file
access. Sound output, camera/microphone/display capture, clicks, scrolling, keyboard input
and author dialogs are disabled; active, unpaused lock-screen pages receive coalesced
synthetic DOM hover events (`pointermove` / `mousemove` / `mouseover` / `mouseout` /
`mouseenter` / `mouseleave` in device pixels, without browser-native CSS `:hover` since the
scheduling window is never ordered into WindowServer), and live media integration and audio
response follow the wallpaper's saved settings on active lock-screen and screen-saver
surfaces (see [Audio, media, cursor and the Enabled state](#audio-media-cursor-and-the-enabled-state)). Pause freezes page execution and retains the compositor
tree; it does not resume playback the user paused. **Animate lock screen** takes them like
a scene: the page loads and draws its first frame live, settles as the desktop picture,
then holds a frame and runs again while the Mac is locked. The page's paused state is the
one the surface tracks: a page loaded paused while the surface counted it as playing kept
its first frame (often black or grey) through the settling and through a lock in its first
seconds. A page with an audio listener hears silence (128 zeros) once a second while it
plays without live system audio, the desktop's spacing for a quiet stretch: Wallpaper Engine keeps calling the listener
through silence, and a visualiser that starts its idle animation only after the first call
otherwise never moves. Its `requestAnimationFrame` is held to the published frame rate,
as on the desktop ([frame-rate limit](web-wallpapers.md#frame-rate-limit)), so a 30 fps
cap or the reduced rate on battery applies here too instead of WebKit's cadence near 60.
The published effective render scale (held to 50–100% for web pages) and the app's
resolved lowercase BCP-47 `language` (`applyGeneralProperties({ fps, language })`) reach
the page as well, updating live without restarting the surface.
The page's scheduling window is never ordered on screen: the native host displays its
exported layer tree. Where WebKit exposes window-occlusion control, the page ignores
that hidden window and follows the host's explicit pause and resume instead, as a
desktop web wallpaper does. The scheduling window must not throttle a visible exported page.
The page is laid out in the display's device pixels as on the desktop
([device-pixel layout](web-wallpapers.md#device-pixel-layout)), so it keeps its layout when the
Mac locks. Pausing or resuming waits on the page itself for at most
5 seconds (its properties, its media, the held frame) and then goes on without it: a heavy
page can take longer to rebuild after a resume, especially when its WebKit process has
reached its memory limit, and that is not a failure. Only WebKit not suspending or
resuming the page within 15 seconds is, and it is reported like any other surface error.

## Caveats

- **Different wallpaper for each desktop** and animated lock-screen wallpaper require different
  Desktop ownership. Settings prevents enabling both for an active independent
  display; choose another automatic mode or turn animated lock-screen wallpaper off.
  Screen-saver-only mode can still use the currently applied content. See
  [Space-based wallpaper choices](spaces.md).
- It requires macOS 26 or later. On earlier releases the app does not start the
  service, Settings reports "Requires macOS 26 or later", and the extension refuses
  the system's connection: the private protocol it speaks has only been verified on
  macOS 26 and 27.
- It uses private macOS wallpaper APIs and wallpaper-store formats that may change;
  it may stop working after an OS update, and rendering is not guaranteed on every
  macOS release.
- Lock-screen animation replaces Desktop; screen-saver playback replaces Idle.
  Selection changes reload the wallpaper service, and unsupported per-display
  configurations are rejected rather than converted destructively.
- Playback respects the pause and battery settings, the reduced-quality frame
  rate, and the effective internal render scale that Performance settings, battery
  power, Low Power Mode, heat or a low battery put in force (`LockScreenScene.renderScale`,
  clamped to `0.25...1.0` for scenes via `owe_scene_wallpaper_set_render_scale` and
  `0.5...1.0` for web pages, defaulting to `1.0` for manifests written by older apps;
  plain videos omit it). The [2D scene resolution](performance.md#2d-scene-resolution) is
  intentionally not carried: the extension never sets `Display` resolution so a 2D scene
  there stays rasterized at its canvas size (the engine's default) within ExtensionKit
  memory limits. The lock screen covering the desktop does not pause it. A change made
  while the Mac is locked has not been exercised.
- The extension answers the whole private wallpaper-service protocol, 21 requests on
  macOS 27.0. macOS drops the connection of an extension that cannot answer a request,
  or answers it with another reply type, and the service also sends requests
  WallpaperMachine has no use for: downloads, skipping shuffled content, context-menu
  items, added wallpapers, migration and debugging. Those get an immediate "nothing to
  do" reply; the service's own wake notice makes every surface re-check whether it
  should be presenting, and its time-change notice is ignored.

## When activation fails

If the renderer fails, or misses the extension's own 30-second first-frame deadline,
the extension writes the reason to its readiness file and the status row shows it.
Configuration-loading failures and incompatible extension copies produce a specific
error without waiting for the timeout: the app publishes `activation-request.json`
alongside the manifest and the extension answers in `extension-status.json` with the
activation revision, its bundle path, supported configuration version and any loading
error. Reports for an earlier revision are ignored, and a successful configuration
report is not frame readiness. For older extensions that cannot send this report, a
timed-out activation checks the current user's running extension paths and identifies
a different app copy when one is found; otherwise the generic "macOS did not load the
lock-screen renderer" message means no matching frame acknowledgement arrived. A
renderer the user switched off in macOS is told apart earlier still, while registering,
and stops activation at once ([App copies and registration](#app-copies-and-registration)).

The extension keeps a bounded log at
`~/Library/Application Support/WallpaperMachine/LockScreenExchange/extension.log`
(included in the [diagnostics report](diagnostics.md#diagnostics-report)). The app and
extension exchange files only in that directory, never through the extension's
sandbox container, so macOS does not ask the app for access to another app's data;
the extension removes files earlier releases left in that container. Startup and
first-frame failures stop the surface and invalidate its context rather than leaving
the last backing frame hosted as a successful replacement. A retry with the same
wallpaper identity creates a new generation, a healthy same-identity update keeps its
context, and completion or readiness callbacks from an older generation cannot remove
or acknowledge its replacement.

### App copies and registration

Every copy of the app on disk can register the same
extension identifier, including Debug builds and worktrees. Before activating either
native mode, WallpaperMachine reconciles registrations to the **currently running
app**: it validates its bundled renderer, lists all versions and physical copies with
`pluginkit -m -A -D -v -i app.wallpapermachine.wallpaper-extension`, registers its own
app and extension, unregisters other copies of the same app from LaunchServices and
PlugInKit, then reads the registry again to confirm only its own extension remains.
An already correct registration is left alone. App bundles, worktrees and build
output are preserved, so Release and Debug copies can stay on disk. A missing or
invalid current renderer stops activation, an unrelated bundle occupying an old
registration's path is never unregistered, and failed discovery never authorizes
cleanup.

Registration commands run off the UI thread with cancellation and a ten-second
deadline each. Registration never changes extension elections, resets the system
registry, installs apps or restarts app copies. Snapshot refreshes share an
in-progress attempt (neither restarting it nor resetting the automatic recovery
limit), and changing a native-mode switch or shutting down cancels pending
preparation before it can publish. Registration alone does not establish playback:
activation still waits for the matching first-frame acknowledgement.

The same registry listing carries the user's election for the renderer as the first
character of each line (`pluginkit(8)`): blank when the user never chose, which is the
normal state, `+` to use it, `-` to ignore it, `=` superseded, `!` for debugging.
Only `-` on this app's copy is acted on. If it reads `-`, activation stops before
anything is published, without the 35-second wait, and the row says macOS has the
renderer switched off and Retry turns it back on. Retry, from either the lock-screen
or the screen-saver row, then runs `pluginkit -e use -i
app.wallpapermachine.wallpaper-extension` once and reads the registry again; if macOS
still reports the renderer ignored the row says so and points to System Settings, and
every further Retry tries once more. That command is the only place the app changes an
election and it runs only for that click: the monitor, snapshot refreshes, a relaunch,
switching a mode off or on (the offer is also dropped once both are off), a different
earlier failure and a click that finds nothing to activate never run it.
The other marks are logged and do not stop activation. The repair is skipped when this
copy's election is not `-` (for example after the user switched it on in System
Settings). It leaves the election at `+`; `pluginkit -e default -i
app.wallpapermachine.wallpaper-extension` clears it again.

Once the registry confirms this app's extension (never after a failure or a
cancellation), activation ends leftover renderer processes. macOS can hand requests to
an extension process that is already running instead of launching the registered
binary, so a helper left behind by another copy or by an earlier build stalls
activation until it is gone. The app lists this user's processes of the extension
executable, identified by the kernel-reported path, the bundle identifier and the
process start time, and ends those that cannot serve the registered copy: a process
running from a different bundle, or one whose executable was replaced in place after the
process started. A replacement shows either as an executable created or modified after
the process started (a rebuild) or, for a copy that keeps its source's file dates
(`ditto`, `cp -p`, Finder over an existing file), as a running build UUID that is not
among the registered executable's (compared as described below). An unreadable build on
either side keeps the process.

A process whose files are gone is the state an in-app update leaves behind: the
updater renames the old app aside and deletes it before the new one opens, so macOS no
longer reports a path for the old helper, which keeps running until its idle grace
ends. Such a process is recognised by its name, its owner and the build UUID the kernel
recorded when it started (`proc_pid_rusage`), which stays readable after the file is
deleted. It is ended when that UUID is not among the UUIDs (`LC_UUID`, one per
architecture slice) of the registered extension executable, which the app reads from
disk. File dates are not used for this: `ditto`, which the updater copies with, carries
the release's own file dates into the installed copy, and those are normally older than
the moment the old helper started. A process that runs the same build as the registered
executable, or whose build or the registered executable's cannot be read, is left alone
and logged at debug level. A process that has already exited and is only waiting to be
collected is not listed.

Each ended process gets SIGTERM and up to two seconds to exit; only survivors get
SIGKILL. Before every signal the app reads the pid again and sends it only if the
executable path (or, without one, the name) and start time still match, so a reused
pid is never hit. Only the extension helper that ExtensionKit starts again on demand is
ended: the app, other app copies and WallpaperAgent are never signalled. Ending a
process is best effort: a refused signal is logged and activation continues to the
timeout diagnostics below.

macOS can rediscover a copy after a build or launch, so unregistering it is not a
permanent exclusion. If a current diagnostic (or a legacy timeout's process-path check)
identifies another copy, the app restores its owned selections and makes one fresh
activation attempt with a new revision, repeating registration repair and ending
leftover renderer processes again. If that also fails, it restores the selections and
shows **Retry**; close other running copies before retrying. Ordinary two-second
refreshes do not rewrite registration. Startup logs include the extension bundle path
and configuration version, because checking only the identifier does not prove which
copy macOS loaded.

### Idle exit

The extension exits 30 seconds after its last wallpaper-service
connection closes, provided no lock-screen, screen-saver or preview surface is alive;
a new connection or surface in that window keeps it. Without this, RunningBoard hands
an already-running extension process to WallpaperAgent even after macOS has
registered another copy (an update or another build). That process never receives the
new connection, and WallpaperAgent processes requests one at a time, so each System
Settings query stalls for about 30 seconds while wallpaper choices, the lock screen
and the screen saver wait behind it. Activation ends a process from an older build that
lingers (see [App copies and registration](#app-copies-and-registration)), and macOS
starts the registered copy on the next request. That includes the helper left by the
in-app updater. A process that cannot be told apart from the registered build (the same
build, or one whose build cannot be read) is left alone; quit it with
`pkill -x WallpaperMachineExtension` or log out.

### What the logs record

Beyond failures, the extension and the app log a few measurements, so that decisions
about the private wallpaper-service requests rest on what real activations do. They
change no behavior, and none has yet been read from a real activation, so this page
states no latency or request finding.

In `extension.log`:

- `Acquired id=... firstFrameAfter=3.4s`: the time from the request arriving to the reply
  that carries the surface, which is when WallpaperAgent receives its first frame. From
  10 seconds the line adds `(slow)`, and from 20 seconds `(near limit)` together with
  `First frame took 21.0 s; WallpaperAgent gives up at about 31.0 s`. WallpaperAgent was
  observed to stop waiting after about 31 seconds on macOS 27, and the extension's own
  deadline is 30. A failed acquire logs `Acquire failed display=... after X s: <reason>`.
- `Connection closed pid=... served=K open=M surfaces=S`: one line per wallpaper-service
  connection, with the requests it carried, the connections still open and the surfaces
  still alive. `served=0` is a connection that opened and closed without asking for
  anything. Nothing acts on it.
- `Request shape acquire: <type> destination destination.size ...` (and `update`): the field
  names an acquire or update request carries, once per distinct shape per launch. Only
  names are recorded, never what they hold: no paths, titles, identifiers or sizes; dictionary
  keys and set members, which are data, are left out, and a name that is not a plain
  identifier shows as `?`. The line is capped in length.
- `Held display=… stage=… reason=…`: the scene engine could not draw the scene with Native
  Metal (nothing else may), or the extension's players could not play a video (`stage=video`),
  so the surface holds its last frame or its preview picture. Once per failure. See [Scene
  renderer](#scene-renderer) and [Plain video wallpapers](#plain-video-wallpapers).
- `Backend display=… drew=native Metal`: once per surface after its first frame.
- `Backend display=… drew=AVFoundation video`: the first frame of a plain video came from the
  AVFoundation player (`drew=WebM video` for the WebM player); `Held display=… stage=video
  reason=…` says why a clip neither could play is held.

In the app log (the [diagnostics report](diagnostics.md#diagnostics-report) includes it):
`Native lock screen: first frame acknowledged after 4.2 s (waited from selection reload)`
is how long the app waited, from applying the selection (which reloads the wallpaper
service when the selection changed) to the first acknowledged frame, so it includes that
reload; a timeout logs `no first frame acknowledged after 35.0 s` (or adds `waited` to the
running-copy line) instead.

```sh
grep 'firstFrameAfter\|First frame took\|Connection closed\|Request shape' ~/Library/Application\ Support/WallpaperMachine/LockScreenExchange/extension.log
```

## Turning it off

Disabling either control restores only its still-owned selections. Quitting restores
both. Wallpaper and screen-saver changes made elsewhere are preserved.

If the native provider replaced a desktop poster, quit restores the native selection
first, then waits for WallpaperAgent's asynchronous reload and restores the poster's
saved original (poster ownership and the quit wait are described in
[desktop picture](desktop-picture.md#quitting)).
Both writers use `SystemWallpaperStore`'s explicit transaction queue, which stays
held across asynchronous waits. Native takeover first cancels and drains pending
poster writes. A reload waits for the verified old WallpaperAgent process to exit
and a replacement to start after the store write, then checks the changed selections;
a `LastUse` timestamp updated by WallpaperAgent as it loads or shows a choice is ignored
during that check, while changes to `Content`, `LastSet` or other fields still detect an
external edit.
A stale save is retried only where the selection still matches the pre-write value;
a different external choice is preserved and reported, never overwritten by a retry.
The native journal is pruned only after confirmation, including partial restores.
Cancellation or timeout leaves recovery information available for the next attempt.
If restoration still fails after the wait, or takes longer than 20 seconds, a user's quit is
cancelled and an alert gives the error; it also stays in the menu bar (and native-feature status) so the
user can retry. An update's quit goes on instead and leaves the journal to the new version
([updates](desktop-picture.md#updates)). A failed activation also restores native selections. If that
restoration fails, the service keeps desktop ownership and poster synchronization
stays suspended until restoration succeeds; the picture API's temporary stand-in
must not become a new poster original. Live desktop playback is independent of this
poster handoff. The poster ledger keeps a poster and its original while either the
live journal or its archive can put it back, so a replay after relaunch can restore the
user's picture even when desktop writing is switched off
([the journal of originals](desktop-picture.md#the-journal-of-originals)).

## Background checks and recovery

The service keeps one two-second monitor while a mode can still refresh safely,
recovery is complete, and shutdown has not begun. The timer may fire up to a second
late so the system can share the wakeup with other timers: its tick only reconciles
state that has no notification of its own (a battery pause, a new Space, a choice in
System Settings), and it never fires early. Busy refreshes keep the timer but
skip its work; an active request with no wallpapers still checks for a later
wallpaper; disabling both modes or shutting down cancels the timer immediately. A
shared error stops automatic monitoring until an explicit retry or another existing
refresh path succeeds. A lock-screen-only acknowledgement timeout does not stop
monitoring the retained screen saver, and those checks never restart the failed
lock-screen attempt; disabling the screen saver in that state stops the monitor until
either mode is explicitly reactivated. A pending display-identity lookup does not
clear an error and does not by itself start the monitor; with no error, the same timer
retries an unchanged scene set when the identity resolves. Whether the Mac is locked,
switched away from or dark (`displaysAreAway`, a window-server round trip) is asked only
when a committed display is missing from the scenes, so the steady ticks that find every
display still named do not ask it.

A library refresh, explicit wallpaper reload or managed-asset change invalidates the
content check even when project paths and options stayed identical. The publisher
recalculates its asset fingerprints: changed bytes produce a new immutable
publication, while identical scene records keep the current revision and do not
reload the extension.

A failure a later attempt can get past does not hand the wallpapers back when it
hits modes that are already committed and still requested: WallpaperAgent rewriting
its store between the app's read and write, WallpaperAgent between a restart and its
relaunch, or no first frame within the readiness wait. The committed selection stays
on the lock screen and the monitor publishes again after 2, 4, 8, 16 and 32 seconds,
the status keeping its last progress text. Unrelated refreshes for the same desired scenes
wait out that back-off instead of burning attempts early, while a newer wallpaper or
configuration supersedes the pending retry and starts a fresh retry budget. A sixth
failure in a row for the same target is reported and
restored like any other, with **Retry**. A store race also does not fail an activation
that turns no committed mode off (a first activation, at launch too, a switch or
**Retry**): the journal can still restore everything, so the same back-off tries
again. A restore, a switch turning a mode off and every other failure report at once,
including a switch made while the first activation is still waiting for a frame.
A write that lost the race to WallpaperAgent
wrote nothing, so the selection's next attempt does not count the fields it was about
to take as its own (it would read them as changed outside the app); the recovery
journal keeps them on disk.

macOS keeps a lock-screen renderer whose process ended (a crash, or a process ended
from outside) as its wallpaper and never asks for it again: every update to it fails
and the lock screen stays black. The extension names its process in each readiness
file (`processID`), and the app watches the processes that acknowledged the committed
lock screen with a process-exit source, never by polling. When one exits, the app
publishes the same scenes as a new revision, which makes WallpaperAgent load the
renderer again, and waits for its first frame. A process macOS started in its place
that has already drawn the committed revision is watched instead. More than three
exits within ten minutes restore the system wallpaper with "The lock-screen renderer
stopped repeatedly" and **Retry**. An extension copy older than the field is not
watched. Publishing a new revision (applying another wallpaper, or one of these
recoveries) reloads WallpaperAgent, which ends the processes that drew the old one, so
the app stops watching them before it publishes. It also remembers their process IDs:
an old process can draw and acknowledge the new manifest before the asynchronous reload
ends it. That acknowledgement cannot confirm the replacement or re-arm the old process's
exit watch, even when another refresh interrupts the readiness wait. Only a replacement
process confirms the new revision, so our own reload does not start another recovery.

While the Mac is unlocked, macOS also closes every connection to a renderer that is
drawing nothing wrong and then ends its process, sometimes a few times within minutes.
Once its last connection closes, the extension leaves an empty `released-<pid>` file in
the exchange directory, and removes it when a host connects again. An exit that follows
one is published again like any other but is not counted towards the limit, so a few
of them cannot hand the lock screen back to macOS. The file shows the disconnection,
not why the process then ended, so these exits have a limit of their own: past ten
within ten minutes, each counts like any other exit. The app removes the file of the process that
ended and any left by processes that are gone.

Repeated checks do not rewrite an unchanged recovery journal. New Spaces, choices made
in System Settings and wallpaper-service reloads all rewrite the system wallpaper
store, so each check compares only the store file's identity (device, inode, size,
modification and change times) and rereads the store only after one of them moves;
unchanged inputs also skip the compatibility check. A revision-only store update may
still need a service reload. The recovery union is persisted before the store changes
and pruned only after a successful reload; failed writes, reloads or journal removal
keep it for retry, and a malformed saved linked or inherited baseline fails recovery
before the store changes or the journal is removed. Fields a store write handed back stay
in that union until a reload confirms the write. Until then the next attempt counts one as
its own only where the store still shows the app's choice (WallpaperAgent can write its old
selection back), so asking for a display again after a failed or cancelled reload takes its
fields again instead of reporting them as changed outside the app, and journals the choices
the store holds at that point as their originals.

Reconciliation still covers every Space in the store, including historical and
full-screen Spaces. Each pass indexes desired paths and journal entries for lookups
while keeping the existing traversal and journal order. Both selection and the
shared-store coordinator convert the Spaces dictionary once per decoded snapshot:
confirming or replaying thousands of changed choices after a reload must not bridge
the entire dictionary again for each lookup. Nested updates, including stale-save
replay, detach the child dictionary before editing it to avoid repeatedly copying
the full Spaces dictionary. These optimizations do not prune Apple's Space records,
change ownership or restoration rules, move work off the main actor, or eliminate
concurrent writes.

If the store changes between reading it and the pre-write comparison, selection
recomputes from the latest file, with at most three attempts per synchronization.
Each attempt saves its recovery union before writing, and a failed comparison
does not count planned fields as already owned. Newly created Spaces and native
choices are read again; changes to fields already owned still stop selection.
Only a comparison failure before writing is retried here: reload failures keep
their existing recovery path. Exhausting all three attempts preserves the latest
external store and the recovery journal, then reports the transient failure to
the service. Successful and unchanged checks do no extra work.

Restored fields are kept in `restored-native-selection.plist`, including when one
mode is turned off while the other remains enabled. WallpaperAgent can save the
store it loaded before a restore over that restore (seen after quitting), putting
the extension back after its live journal entry was pruned. Startup reads that
archive even when the live journal no longer exists, before desktop posters start.
Each app-written `current:<revision>` field is taken back independently with its saved original,
even while another field still has an active journal entry. Active originals take
precedence; missing global choices are recovered only for modes taken back this way.
A live global entry records the whole original node, so its newer choices (including
an absent choice) take precedence over archived values even for modes it does not own.
The manually selected WallpaperMachine item in System Settings uses plain `current`
and does not adopt an archived original; it uses the current native fallback when
activated. Other wallpaper choices made since are preserved.

Before pruning the live journal, the app atomically archives the relinquished fields,
replacing older originals for those same fields. A failed archive write keeps the
live recovery journal intact. Fields taken back from the archive join the write-ahead
journal before the next store write, so a failed reload or process exit can still
restore them. Repeated toggles keep one archive entry per node with at most the two
native fields; pruning drops paths no longer represented by the store or live
journal. Archive reads share the existing store-change check and archive writes
happen only when relinquishing fields, with no additional work on settled monitor
ticks or rendering frames.

macOS copies the extension's selection into the fallbacks it reloads (`SystemDefault`
and each Space's `Default`), and a Space created while the feature is on, a new
desktop or a full-screen app's, starts from those copies, so the live store has no
native choice left to restore it to. Such a Space is taken over like any other, with
originals taken from the journaled originals of those fallbacks, and restored to them
when the feature turns off. Taking it over writes nothing while it already shows the
published revision, because every store write restarts WallpaperAgent, which reloads
the wallpaper and the menu bar's tint on every display: a node macOS copied with the
published configuration is journaled as it is, and a display node the Space lacks (new
Spaces have been seen with a node only for the display they were created on) is not added while both its
display's own node and the Space's `Default` show the published revision in each mode
that is on and neither has the extension in a mode that is off. The next store write,
such as a new revision, adds those nodes like any other. A Space created after the last check, just before the
feature turns off, was never journaled; turning off still restores its Default and the
journaled displays' nodes the same way, and keeps the journal for a retry if nothing
native is left to restore them to.

Older app versions — or a transient display that vanishes during a display reconfiguration — can
leave a revisioned `current:<revision>` selection behind without a live journal entry. Recovery
repairs those app-written fields only: it uses surviving system selections or archived originals
first, then macOS's default desktop image if neither survives. That image is a fallback, not a
reconstruction of the lost wallpaper. The resolved image must exist, and its selection is journaled
before any store write so a failed reload can be retried. Unrelated fields, foreign providers and
manually selected plain `current` choices are preserved. This orphan scan runs at startup recovery,
on full native restoration (quit and deactivation) and when relinquishing a native mode back to
desktop posters, not on steady monitor ticks.

## Storage

Native wallpaper assets are isolated copies, using APFS clones where available, and
still require additional disk space. Scene and video wallpapers publish the assets
they reference as immutable `revisions/<fingerprint>/` trees in the exchange
directory (see [User-selected files](user-files.md)
for chosen files); web projects receive a separate read-grant root containing only
that project's referenced managed files.

Snapshot paths are relative to enumeration depth, not the textual spelling of
the source root. System directory aliases and linked ancestors therefore keep
nested asset names intact instead of duplicating part of the project path.
The source directory itself and enumerated assets still cannot be symbolic
links or special files; this does not broaden the extension's read grant.

## Verification

The offscreen suites (service, selection journal, extension registration, frame
backing, presentation authority, the protocol comparison, `LockScreenLiveFeedTests`, and
the screen saver's native-context/WebKit surface) are inventoried under *Lock screen* in
coverage. They never mutate LaunchServices or PlugInKit and
select no real wallpaper. Real idle transitions, password UI, multi-monitor compositor
delivery, live Now Playing and CoreAudio spectrum delivery across lock/unlock/sleep,
sleep/wake visuals, live registration repair, ending a genuinely stale
extension process, macOS choosing the intended extension, switching a really ignored
renderer back on from Retry, the wallpaper service's wake and time-change notices
completing without an error in WallpaperAgent's log, what the timing, connection and
request-shape lines report after a real activation (see [What the logs
record](#what-the-logs-record)) and a moved picture appearing at its position on the lock
screen and as the screen saver (the extension logs `Framing display=… panX=… panY=…` each
time it builds a renderer) and the extension drawing with Native Metal (the
`Backend display=…` line) still require an authorized desktop check. So do
a plain video playing in the AVFoundation layer on a real lock screen and as the screen saver
(that the sandboxed extension may open the clip, hardware decode, the picture hosted in the
compositor's remote layer tree, resuming after sleep) and the held frame and note for a clip
the players cannot open; only the decision, the layout, the failure of the open and the
publication are covered offscreen.

### After sleep, wake, lock and unlock

Each of those events logs one line when the surfaces re-check, and a surface logs a
`Playback` line only when its paused state actually changes:

```sh
grep 'Re-checking presentation\|Playback display' ~/Library/Application\ Support/WallpaperMachine/LockScreenExchange/extension.log
```

`Re-checking presentation (display wake) surfaces=1` names the cause (`display sleep`,
`display wake`, `system sleep`, `system wake`, `session switched away`, `session active`,
`screen locked`, `screen unlocked` or `wallpaper service wake`); the `Playback` line
carries `console=false` while another session has the screens. The `Playback ... paused=` line after it should match the real
display state, including after a wake for which no `display wake` line appears.

### After a macOS update

The first connection each launch compares the extension's declared requests and reply
types with the system's own `WallpaperExtensionXPCProtocol` (read on macOS 27.0; macOS 26
has not been compared) and writes one line to `extension.log`:

```sh
grep 'XPC protocol' ~/Library/Application\ Support/WallpaperMachine/LockScreenExchange/extension.log
```

`XPC protocol matches the system (21 selectors)` means nothing changed. `XPC protocol
drift: missing=[...] extra=[...] differing=[...]` names the requests macOS added
(`missing`), no longer has (`extra`) or now declares with another argument or reply
type (`differing`); a missing or differing request makes macOS drop the connection, so
update `Extension/WallpaperExtensionBridge.h` and `WallpaperExtension.swift` before
the lock screen is trusted on that release. A skipped check is logged as such and
changes nothing. `Unsupported request <selector> answered inertly` appears once per
request kind the extension has nothing to do for.
