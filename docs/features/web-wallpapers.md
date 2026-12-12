# Web wallpapers

Wallpaper Engine projects with `"type": "web"` are HTML pages (`"file"` names the
entry page, usually `index.html`) that talk to their host through
`window.wallpaperPropertyListener`. WallpaperMachine renders them in a
`WKWebView` hosted by the app; the vendored scene renderer never opens a window
for them.

## What the user sees

- [Live preview](wallpaper-properties.md#live-preview) runs an installed project in its
  own window and temporary website data store, with independent playback and
  default mute. It never replaces the desktop page or its stored state.
- With the user's go-ahead, a page that was never on a desktop is also loaded, out of sight
  and off the network (once, or again when its turn was interrupted), for a
  [still of it](wallpaper-carousel.md#web-pages) the wallpaper carousel draws. It shares the
  preview's page: muted, with a temporary website data store, apart from the desktop page.
- Web wallpapers import, download and apply like scene and video wallpapers, and
  their user properties (combos, sliders, colors, text, booleans) are edited in the
  same inspector. Apply pushes the committed values into the running page.
- Switching to a web wallpaper does not show a black or empty page while it loads: the
  picture of the wallpaper it replaces stays over the new page's window until the page has
  loaded and had half a second to paint, then fades out (no fade under Reduce Motion). See
  [wallpaper switching](wallpaper-switching.md).
- Play/Pause, the presentation policy (occluded desktop, display sleep, session
  lock), display assignment, mirroring, and Space posters
  ([desktop picture](desktop-picture.md)) apply to web wallpapers
  the same way they apply to renderer wallpapers. Occlusion is per display: a
  window covering the wallpaper on one screen suspends that page and leaves the
  page on another screen running.
- The Workshop badge reads *Web · built-in web view*; the inspector notes that
  mouse input and audio response reach the page while keyboard input does not.
- Mouse input reaches the page: hover, clicks, drags, right clicks and scrolling
  over the desktop are mirrored into the wallpaper. Finder keeps its icons and
  the desktop keeps every system behavior, so a click on an icon also reaches
  the page. Settings → Desktop & Lock Screen → *Keep windows in place when clicking the
  wallpaper* turns off macOS's "Click wallpaper to reveal desktop" option (the
  same value System Settings → Desktop & Dock writes) so a click no longer
  slides every window aside.
  Pointer moves reach the page no more often than it draws (60 a second near
  WebKit's default cadence, the display's refresh for a page that draws at it), or as
  often as the [frame-rate limit](#frame-rate-limit) when that is lower (never below
  10), always ending on the position where the pointer stopped; presses, drags, releases,
  scrolls and exits are never delayed or dropped.
- A page can be debugged in Safari. **Settings → Storage → Troubleshooting → Allow
  inspecting web wallpapers** lets Safari's **Develop** menu list the wallpaper
  pages running on this Mac (turn on *Show features for web developers* in Safari's
  settings first) and open the Web Inspector on one. It is off in a release build
  until the user turns it on, takes effect on running pages without a reload and is
  not part of a backup. See [inspecting a web wallpaper](diagnostics.md#inspecting-a-web-wallpaper).
- On macOS 26+, **Animate lock screen** and **Use wallpaper as screen saver** present
  web and still-image projects through the native extension, as live pages. They use
  committed properties and isolated file copies, without sound output, capture, clicks or
  keyboard input (active lock-screen pages receive hover cursor events, and live media and
  audio response follow each wallpaper's saved settings). See [web and still wallpapers](lock-screen.md#web-and-still-wallpapers)
  and [Screen saver](lock-screen.md#use-wallpaper-as-screen-saver) for activation,
  independent selection and verification limits.

## Host protocol

The page is loaded from `file://` with read access to its project folder, matching
Wallpaper Engine's CEF host: ES modules, `fetch()` and media inside the project
folder work, and `location.protocol` is `file:`. The top frame cannot navigate away
from the entry page; subframes and network requests are unrestricted, plain `http://`
included, as in Chromium. The app and the lock-screen extension relax App Transport
Security for web content only (`NSAllowsArbitraryLoadsInWebContent` in their
`Info.plist`): the app's own requests to Steam, pixiv and GitHub still need HTTPS, and
WebKit still blocks an `http://` subresource of an `https://` page as mixed content.
The sign-in windows are web content too, and load only Steam's and pixiv's HTTPS pages.

Seven scripts are installed at document start, built in one place
(`Shared/WebWallpaperUserScripts.swift`) for the desktop page, the preview and the
screen-saver web surface alike; desktop and preview pages get a copy built for each
document. The host script (`Shared/WebWallpaperProtocol.swift`) is the author API and
everything in the table below, and runs in the main frame only. The other six close
gaps between WebKit and Chromium and enforce host rules: file requests, error stacks
([below](#error-stacks)), idle callbacks ([below](#idle-callbacks)), fonts
([below](#windows-fonts)), WebAudio master gain ([below](#page-sound)) and native drag
suppression. The first one is described here. WebKit
answers a `fetch()` or `XMLHttpRequest` of a project file with status 0 and no
headers, where Chromium answers 200 with a `Content-Type` taken from the extension. The script gives a found `file://` GET/HEAD response that status and
type, so loaders that check `ok`, and WebGL exports (Unity, Emscripten) that call
`WebAssembly.instantiateStreaming`, start. Served `.wasm` responses are compiled from
their bytes rather than by WebKit's streaming compiler, which was slower to boot a
large module. Missing, failed and aborted requests, non-file responses and all
bodies stay native: nothing is copied, retried or run per frame.

That file-request script runs in every frame, so a page that hosts its player in an
iframe of a project file, or in a `srcdoc` or script-created frame, gets the same
answers as the page itself; it installs once per document and marks it with a
non-enumerable `window.__mweFileCompat`. A subframe gets nothing else but
[idle callbacks](#idle-callbacks), the [font aliases](#windows-fonts) and (for
same-origin / `srcdoc` subframes) the [WebAudio master gain](#page-sound): no
`wallpaperPropertyListener` delivery, no audio, media or random-file registration,
and the host drops any message on the host channel that does not come from the main
frame, so a frame (a remote embed included) cannot subscribe to audio or ask for
files on the wallpaper's behalf. A frame served over http(s) keeps its own `fetch` and `XMLHttpRequest`.
Web workers are out of reach of a user script, so a worker's own `fetch` of a project
file still sees WebKit's status 0.

### Error stacks

Chromium's `Error().stack` starts with a `Name: message` line and gives each frame as
`    at function (location)`, or `    at location` for top-level code and anonymous
functions; WebKit writes `function@location` lines and no header. A page written for
Wallpaper Engine that reads its caller off a fixed line of a stack, as a common logging
helper built at start-up does, got `undefined` there and threw before it set up its
canvas, property listener and animation loop, leaving only its plain background. The
error-stack script (`Shared/WebWallpaperErrorStacks.swift`) runs first in every frame and
replaces `Error` and its native subclasses with constructors that build the browser's own
error (same prototype, so `instanceof`, `constructor` and `extends Error` are unchanged),
leave their own frame out, and give it a `stack` in V8's format, written from WebKit's
frames when first read. Built-in frames read `at name (<anonymous>)`; `new ` before a
constructor's frame and the receiver's type before a method name are not reproduced.
`Error.stackTraceLimit` and `Error.captureStackTrace` keep working, and `stack` can be
assigned. Errors the engine raises itself (a `TypeError` from reading a property of
`undefined`) are not built through a constructor and keep WebKit's format.

### Idle callbacks

Chromium has `requestIdleCallback` and `cancelIdleCallback`; WebKit on macOS has neither, so a
page written for Wallpaper Engine that calls `window.requestIdleCallback` without checking
threw a `TypeError` there. A visualizer that asks for an idle callback in its start-up, just
before its first `requestAnimationFrame`, stopped at that line and drew nothing while its
audio listener still received the spectrum. The idle-callback script
(`Shared/WebWallpaperIdleCallbacks.swift`) runs in every frame, whatever its protocol, and
defines both functions where the browser lacks them; a WebKit that has its own keeps it.

It follows the specification's idle periods with the longest one Chromium gives, 50 ms. A
callback runs in the next period, which starts on a timer once the previous one has ended;
callbacks requested from inside a period wait for the next one, so a callback that asks
again from its own body runs at most 20 times a second, not at the timer clamp.
`timeRemaining()` counts down to the end of the period, and callbacks still waiting when it
reaches zero move to the next one. A `timeout` runs a callback that is still waiting with
`didTimeout` true and no time remaining. A callback that throws is reported, and the rest of
the period's callbacks still run. Nothing runs while nothing is waiting.

### Windows fonts

Wallpaper Engine runs a web wallpaper in Chromium on Windows, which finds the fonts a stock
Windows has; WebKit on a Mac finds none of them, so a family it lacks falls to the page's
next family or the standard font, and CoreText's cascade takes Chinese from Songti, a serif
capped at bold. A heading set in `900 26pt SimHei` was a thin Song face where Wallpaper
Engine draws a heavy sans, and a stack that starts with `Segoe UI` set its separators a third
wider. The font script (`Shared/WebWallpaperFontAliases.swift`) runs in every frame of a
page served from a file or the app, before the page's own style, and declares for each
Windows font this Mac does not have an `@font-face` per name of the font that maps it to the
macOS face standing in for it: `SimHei`, `Microsoft YaHei` and `DengXian` (and their Chinese
names) to PingFang SC, `Microsoft JhengHei` to PingFang TC, `SimSun` to Songti SC, `KaiTi` to
Kaiti SC, `Yu Gothic`, `Meiryo` and `MS Gothic` to Hiragino Sans, `MS Mincho` to Hiragino Mincho
ProN and `Malgun Gothic` to Apple SD Gothic Neo, regular for weights below 550 and the heavy
face from there (`SimHei` and `KaiTi` answer the Han range only, since stock Windows has
neither and their Latin goes to the page's next family); `Segoe UI`, `Calibri`, `Cambria` and
`Consolas` to PT Sans, PT Sans, Charter and Andale Mono, scaled by `size-adjust` (98.7, 93,
99.6 and 91.6 percent) to the real fonts' digit advance, the same stand-ins and numbers
as the scene renderer's text. A font is left alone when it is installed, which is told for
the four Latin fonts by the width of their digits (macOS answers `Calibri` with a
Helvetica-width substitute of its own, and Office for Mac installs the real fonts) and for
the others by text set in the name measuring other than the fallback; a font the page
declares for the same name later in its own style takes precedence, since the script's
style is first in the document, and a page served over http(s) is left as it is. The script
installs once per document and marks it with a non-enumerable `window.__mweFontAliases`.

| Call into the page | When |
|---|---|
| `wallpaperPropertyListener.applyUserProperties({ id: { value, type, … } })` | Once after load with every property, then after an Apply with only the properties whose values changed; colors are `"r g b"` floats in 0–1 as in `project.json` |
| `wallpaperPropertyListener.applyGeneralProperties({ fps, language })` | Once after load, then when the display's target FPS or the app's resolved lowercase BCP-47 `language` (e.g. `en-us`, `zh-cn`, `ja-jp`) changes; below the rate the page draws at (60 by default) the host also [enforces the limit](#frame-rate-limit) |
| `wallpaperPropertyListener.setPaused(bool)` | Play/Pause, battery Pause, presentation suspension; the page's cooperative half, the host suspends it as well ([Suspension](#runtime-shape)) |
| `wallpaperPropertyListener.userDirectoryFilesAddedOrChanged(property, files)` / `userDirectoryFilesRemoved(property, files)` | A watched `fetchall` folder gained or lost files |

Combo values reach the page with the selected option's authored JSON type: a
numeric option stays a number, a boolean a boolean, and `"3"` a string. The
inspector and saved overrides still use string selection keys; conversion happens
only when the Web payload is exported, so strict comparisons and `switch`
statements in the page keep working. Property `order`/`index` values are ordering
hints, not identity: fractional values are preserved and properties that share one
all stay, in declaration order.

Each property reaches the page as Wallpaper Engine hands it over: its `project.json`
definition with the current `value` in it. Beside `value` and `type` that is `text`,
`order` and `condition`, a slider's `min`, `max`, `step`, `precision` and `fraction`,
a combo's `options` (`{ label, value }`), and a file or directory's authored
`fileType`. Pages read the definition, not only the value: a combo parser that
falls back to `options[0]` or a slider clamped to `min`/`max` threw or misread when
it was missing, and the throw left every property unapplied. A project that declares
`general.supportsaudioprocessing` also gets Wallpaper Engine's built-in
`audioprocessing` bool, which it does not list itself; it follows the wallpaper's
[Audio response](#audio-response) setting, and visualizers that gate drawing on it
stayed blank without it. Like any property change, turning the setting over rebuilds
a lock-screen or screen-saver page rather than updating it in place. A property the
project declares under that id is passed as authored.

Assigning `wallpaperPropertyListener` is not a delivery, as in Wallpaper Engine: the
host never calls a listener from inside the statement that assigned it, and a
listener that replaces one which already took the values in hears nothing until a
value changes. A page that assigns its listener while it renders, as a React
component body does, would otherwise set state inside its own render on every pass
and loop until React gave up and left the page blank. What the page has not taken
in (properties, the pause state and directory files that arrived before it had a
listener or a handler, or that its handler threw on) is replayed once the turn that
assigned the listener is over, so pages that install the listener from a deferred
module still start. A listener that a handler assigns during that replay gets
another pass after it, so a handler the replaced listener lacked still hears what it
is owed; a pass follows only one the page took something in from, so a handler that
throws and assigns a listener every time is not called in a loop.

`applyUserProperties` and `applyGeneralProperties` follow Wallpaper Engine's
contract: the first delivery the page takes in carries every property, and every
later one only the properties whose values differ, in any key order; nothing is
called when nothing differs. The host resends the whole committed set on each
apply (the screen saver on every reconcile, pause toggles included) and the shared
host script works out the difference against what the page last accepted, so a
page that tests each key sees the same calls on the desktop, in the preview and on
the lock screen. A reloaded document and a content-process restart start from the
whole set; a handler that is missing or throws has not taken a delivery in, so the
next call is measured against what it last accepted. A `file`
property the host stages again counts as changed once even though its value reads the
same: the staged path is built from the property and the file's name, so a file
reselected after it was edited, or another folder's file of the same name, arrives
under the path the page already has, and the desktop host passes the restaged property ids
along with the payload (`restagedFiles` of `WebWallpaperHost.stageAssets`). A paused
page draws that change like any edit, and a handler that threw on it, or was
missing when it arrived, is sent it again. A page
that rebuilt itself from the payload on every edit has to keep its earlier values,
as it must under Wallpaper Engine. `setPaused` is not deduplicated.

### Frame-rate limit

WebKit gives a page no frame-rate control, and a page is free to ignore the `fps`
it is told, so a limit below the rate the page draws at (60 unless noted below) is
enforced on the page's own `requestAnimationFrame`
(`Shared/WebWallpaperFramePacer.swift`, evaluated inside the host script). Callbacks
are held to the limit and run on the first display frame at or after their slot,
with that frame's own timestamp, so the page's time arithmetic is unchanged and
only the number of callbacks falls. Slots advance by one interval from the previous
slot, so a limit that does not divide the display cadence still averages its rate
(40 on a 60 Hz cadence runs two callbacks in three frames), and a stall longer than
one interval resumes at the limit instead of catching up in a burst. A callback
that throws is reported as an error of the page and does not stop the others, one
that requests again runs on a later frame, and cancelling inside a frame skips a
callback that has not run yet. With no limit, or one that reaches the rate the
page draws at, the page keeps WebKit's own function: native handles, native
timestamps, native errors. That rate is near 60 by default, because WebKit prefers
about 60 rendering updates per second even on a faster display; the display's own
refresh on one that refreshes slower than 60 Hz; and the full refresh for a page
`WebWallpaperHost` created to draw at it ([frame rate](#runtime-shape)), where the
descriptor's `fps` has reached the refresh, so nothing is held. The pacer itself
never works above 60. The host tells each page its display's refresh on every apply
(`WebWallpaperPage.applyDisplayRefreshRate`, from the same reading that decides the
full refresh), so a display moving to another refresh retunes the limit of a
running page without a reload.

The limit is the descriptor's `fps`, which already includes the Reduced-quality
frame rate (from the battery, Low Power Mode, heat or a low battery) and the Performance cap ([frame-rate limit](performance.md#quality)).
It is part of each document's script, so even the first `requestAnimationFrame`
call of a page, a reload and a content-process restart are paced; a change on a
running page (a Performance or power-source change) is sent together with
`applyGeneralProperties` and applies from the next frame without reloading, and
callbacks already waiting are kept. It is logged at debug level
(`frame limit <n|none>`). The lock-screen and screen-saver surface
(`ScreenSaverWebSurface`) builds its page with the same limit from the published `fps`
and retunes it with each property delivery, so a page there draws no more often than on
the desktop; its readiness check waits two paced frames, at most two intervals of the limit.

### Device-pixel layout

Wallpaper Engine starts its Chromium with `force-device-scale-factor=1` (read off
`webwallpaper64.exe`, 2.8.42), so a web wallpaper is laid out in its display's device pixels:
`devicePixelRatio` is 1 and `innerWidth` is the display's width in pixels, whatever the
system's scaling. WebKit lays a page out in points, which on a Retina display gave the page
half the CSS pixels across: everything a page sizes in CSS pixels (text, panels, a
visualiser's radius, a game board) came out twice the size Wallpaper Engine draws it at, and
what did not fit was cut off. `WebWallpaperPage` zooms its web view out by the backing scale of
the window it is in (`WKWebView.pageZoom`, `WebWallpaperProtocol.pageZoom(forBackingScale:)`),
which gives the same layout: one CSS pixel per device pixel, `devicePixelRatio` 1, width media
queries against the pixel width, and still one rendered pixel per device pixel, so nothing is
drawn softer. WebKit does not apply the zoom to `window.screen`, so the host script reports
`screen.width`, `height`, `availWidth` and `availHeight` in device pixels while the scale is
above 1 (a page that sizes its canvas from `screen.width` would otherwise cover part of the
display), and leaves WebKit's own properties at 1.

The web view reports its window's backing scale itself when it joins the window, which the host
does before the first load, so a document starts with the layout and the first read of a page
already sees it; it is part of each document's script like the frame-rate limit. A window that
moves to a display with another scale relays the running page out without a reload, and WebKit
raises a `resize` event for it. The preview lays its page out the same way for its own window,
and the lock-screen and screen-saver surface zooms its page out by the scale it draws at, so
the wallpaper keeps its layout when the Mac locks. Compared with Wallpaper Engine's frames of
the local Workshop pages in a VM (reference frames),
a fixed-size game board and a visualiser's circle that were twice Wallpaper Engine's size now
match it.

A page that sizes a canvas from `innerWidth` without `devicePixelRatio` used to draw a quarter of
the display's pixels and be stretched; it now draws every pixel, as under Wallpaper Engine. The
pages that read the ratio draw the same number of pixels as before. The **Internal render scale**
below still multiplies the ratio, now from 1.

### Render scale

WebKit has no render target the host can shrink, so the **Internal render scale**
setting ([performance](performance.md#quality)) reaches a page as a multiplier of
`window.devicePixelRatio`. The shared host script
(`Shared/WebWallpaperProtocol.swift`) installs an accessor for the property only
while the scale is below 1 and puts WebKit's own descriptor back when it returns to
1, so a full-scale page runs on the native property. The scale is
`BridgeWebWallpaper.renderScale`: the saved scale, or the lower of the saved scale and the
reduced-quality profile's while Reduced quality is selected on battery or a reduced-quality
request from Low Power Mode, heat or a low battery holds (it never raises a lower saved
scale). It is held to 50-100% for a page.
Like the frame-rate limit it is part of each document's script, so the very first
read of a page, a reload and a content-process restart already see it. A change on
a running page (a Performance or power-source change) is delivered without a reload
and raises one `resize` event on the window, however many changes share a turn, so
pages that rebuild their canvas or WebGL buffers on `resize` pick it up; the
value a document starts with raises none. Changes are logged at debug level
(`render scale <n>`). A page that assigns `devicePixelRatio` itself keeps its own
value. The native lock-screen and screen-saver web surface receives the same published
render scale (held to 50-100%); the live preview is never scaled.

The page may call `wallpaperRegisterAudioListener`, the five
`wallpaperRegisterMedia*Listener` functions (status, properties, thumbnail,
playback, timeline) and `wallpaperRequestRandomFileForProperty`.
`window.wallpaperMediaIntegration` exposes the playback constants under both
documented spellings, `PLAYBACK_PLAYING` / `PLAYBACK_PAUSED` / `PLAYBACK_STOPPED`
and `playback.PLAYING` / `.PAUSED` / `.STOPPED`, with values 0, 1 and 2.
Registering a listener replaces the previous one, and each listener fires only when
its own part of the state changed. A page that registers after load is given the
current state. Audio, media and directory delivery all stop while a page is
suspended (covered, or paused once it has drawn) and resume when it comes back:
media state is re-derived on resume, and directory additions and removals are held
across the suspension and replayed in order.

The wallpaper web view has exactly one `WKScriptMessageHandler`, named
`mweWallpaper`, carrying listener registration, random-file requests and the page's
own errors and warnings for the log ([diagnostics](diagnostics.md#inspecting-a-web-wallpaper));
it is removed when the page stops. The desktop page and the screen-saver surface both read it
through `WebWallpaperProtocol.PageMessage`, which drops anything but a known tag with
well-formed fields: a random-file request needs a request id of 1 to 128 characters and a
property name of 1 to 256.

## Runtime shape

- Rust (`Renderer/Bridge`): `WallpaperProjectType::Web` entries are
  `supported`. `ActivationInputs::build()` routes web projects away from the scene
  engine and `build_web()` yields one `WebWallpaperDesc` per assigned display
  (mirrors included). The uniffi call `web_wallpapers()` exposes them as
  `BridgeWebWallpaper` (display id, project path, entry file, fps, effective render
  scale, paused, volume, mute, audio and media consent, and the effective property
  values as the `applyUserProperties` payload). A running web wallpaper makes the
  render-scale control applicable. The same web descriptors are exported to the
  native lock screen and screen saver as lock-screen scenes with a web entry file.
- Swift (`App/Services/WebWallpaper/`): `WebWallpaperHost` re-reads
  `webWallpapers()` on every snapshot and diffs it against one `WebWallpaperWindow`
  (`MWEWebWallpaperDesktopWindow`, desktop level, all Spaces, mouse-transparent) per
  display. `WebWallpaperPage` owns the `WKWebView`, the user scripts (installed again
  with the committed frame-rate limit and render scale on every `load()`),
  property/pause delivery,
  host-side suspension and content-process recovery.
- **Desktop transition composition:** `WebWallpaperBackgroundView` supplies the
  desktop window's black background through a `CAMetalLayer`. When AppKit creates
  that backing layer, it submits one opaque black 1×1 drawable, stretched behind
  the web view. It keeps the submitted surface through resizing and page
  suspension, with no display link, timer, repeated GPU submission or CPU wait
  for GPU completion. The ordinary black layer remains the fallback if Metal is
  unavailable; failures to submit the frame are logged.
  A live Metal surface prevents the Stage Manager transition from holding a
  frozen picture of this window on macOS 27. An empty Metal layer or image queue
  is insufficient: the frame must actually be submitted. This uses a small,
  bounded Metal allocation and one GPU submission per backing layer. Battery
  impact has not been measured.
  `WebWallpaperWindowComposition` also preserves WindowServer's transition
  surface policy (tag 55, `kCGSNeverFlattenSurfacesDuringSwipesTagBit`) at creation
  and after live resize. AppKit clears the tag after `didEndLiveResize`, so it is
  reapplied on the next main-queue turn. Optional SkyLight entry points are
  resolved once; an unavailable API or rejected tag is logged. The
  [native API example](https://gist.github.com/avaidyam/d3c76df710651edbf4da56bad3fea9d2)
  documents the tag and resize behavior, also checked on macOS 27. The tag alone
  and `NSCGSWindow.allowsFlattening = false` did not resolve #177; the latter is
  not used. New OS versions still need the visible transition check below.
  Distinguish a live web view from a suspension poster before attributing a hold
  to WindowServer: the covered-desktop pause rule can detach the web view while
  its window remains visible.
- **Suspension** does not rely on the page cooperating. `setPaused` is an optional
  listener callback, so a page can ignore it; alongside it the host suspends all
  media playback (suspend and unsuspend, so media the user had paused is not
  started by a resume) and removes the web view from the window tree, which is the
  documented condition for `WKPreferences.inactiveSchedulingPolicy` (`.suspend`).
  A snapshot taken before detaching stays on screen as a placeholder inside the
  window's container view, so the Space poster sync keeps identifying the surface
  by the same content layer, and a suspended page receives no pointer events. The
  document is never reloaded to suspend it, so its JavaScript state survives.
  Two reasons suspend a page and they compose, so clearing one leaves the other in
  force. The presentation policy suspends at once when no pixel can reach the display
  (asleep, locked, a full-screen app, a covered working area). A display that the
  user can see but that is paused only because they chose to play on the display
  they are using ([performance](performance.md#playback)) is not hidden: the
  policy tells the host (`WallpaperPresentationPolicy.isSuspendedInPlainSight`,
  `WebWallpaperHost.setPresentationSuspended(_:forDisplay:stillVisible:)`), and its
  page waits for the first frame like a paused one, including a page created on a
  display that is already paused, so a wallpaper set there is not left black.
  A paused wallpaper suspends once its first frame has had time to draw:
  `BridgeWebWallpaper.paused` is the bridge's composed flag (Play/Pause, battery
  Pause, and the bridge's own presentation and per-display suspension), and
  `WebWallpaperPage.Timing.firstFrameGrace` (3 s, the first settle capture of the
  poster sync) starts when the document has finished loading and its view is in the
  window; time spent covered does not count, and it starts over each time the view
  is put back. The grace exists because
  `didFinish` fires before the first meaningful paint, the bridge defers a battery
  pause until the host reports startup, and a wallpaper can be applied while
  paused; detaching at once would snapshot a blank view and WebKit may not finish
  loading a detached one. A reload or a crash restart puts a paused page back in
  the window tree for its load and suspends it again after its next first frame. The
  grace expiring has no host call behind it, so the page reports it
  (`onHostSuspensionChanged`) and the host drops the global pointer monitor and
  re-elects audio owners; each transition is logged at debug level
  (`host suspension on|off`) so resume latency can be read from the log. Because
  `paused` includes the presentation, a presentation resume also waits for the
  descriptors to be read again, and a presentation change returns no snapshot to
  carry them: `AppDelegate` reconciles the web and native video hosts once the bridge has
  committed the change (or failed to), and the pause that came from the covered
  desktop ends with it. The battery Pause starts and ends with the power source,
  which the renderer applies without a snapshot as well: `PowerSourceMonitor`
  notices the change and the app reads a snapshot again
  ([performance](performance.md#playback)), so the page is detached when the Mac is
  unplugged and runs again when it is plugged in. Values applied while a page is suspended reach it when it
  resumes, not before, with one exception: a changed property payload (the
  inspector's Apply, an image's fit or placement) reaching a page that only its
  pause holds still puts the page back in the window for another first-frame
  grace, so the edit draws, and detaches it again with the frame it drew; the
  host then reads the Space posters again (`onSuspensionPosterRefreshed`). A page
  that is also covered waits for the cover to end. The frame limit and the render
  scale do not wake a paused page: they change how it draws, not what it shows,
  and apply when it plays.
  The frame taken at detach is kept (`suspensionPoster`) and answers the desktop
  poster sync's requests, because WebKit does not promise a snapshot of a detached
  view ([desktop picture](desktop-picture.md#when-a-poster-is-taken)). With its view
  detached, a page that implements no pause listener runs no animation frames, no
  timer callbacks and no CSS animation iterations
  (`WebWallpaperSuspensionTests.testUserPauseStopsFramesTimersAndCSSOfAPageWithoutAListener`
  counts them by wall-clock time inside the detached interval). The energy effect
  on a real desktop is the power benchmark's T4 and has not been measured.
- **Occlusion** is left to `WallpaperPresentationPolicy`. A guarded per-view WebKit
  selector (`_setWindowOcclusionDetectionEnabled:`) disables WebKit's independent
  window-occlusion check; otherwise even a brief Space or Show Desktop transition
  can stop animation frames before the host's settling delay expires. If the
  selector is unavailable, the page keeps WebKit's default scheduling and the
  limitation is logged. This does not change the native screen-saver web
  surface.
- **Frame rate.** The page is told the display's effective frame rate and the app's
  resolved lowercase BCP-47 interface language through
  `applyGeneralProperties({ fps, language })`, and many pages pace their own loop by `fps`.
  WebKit draws a page near 60 fps even on a faster display, and it hands the page
  one pointer move per drawn frame, so hover is held to that rate too. When the
  effective rate reaches the refresh of a display above 60 Hz (the user chose, for
  example, 120 on a 120 Hz display), `WebWallpaperHost` creates the page with
  WebKit's `PreferPageRenderingUpdatesNear60FPSEnabled` feature off, and the page
  then draws, and receives the pointer, at the full refresh. WebKit reads that
  feature only when a web view is created, so a rate change that crosses the
  refresh (the slider, the battery frame rate taking over, or Reduced quality for
  Low Power Mode, heat or a low battery beginning or ending) rebuilds the page;
  a change that stays on one side keeps the document. Those three conditions come
  and go on their own. A page drawing at the full refresh of a fast display reloads,
  and loses whatever it kept in memory, each time one of them lowers its rate below
  that refresh and again when it ends; for heat, `SystemConditionMonitor`'s 45-second
  asymmetric recovery hold window prevents repeated reloads when a Mac hovers at the
  serious thermal boundary. At the
  default rate nothing changes. If the running WebKit no longer offers the feature,
  the page keeps the default cadence and the limitation is logged once. The rebuilt
  page is a new page like any other: it takes in the render scale, the pause, the
  frame limit and the pointer rate of its cadence from the descriptor before it loads.
- **Recovery.** A content process that keeps terminating is restarted on a windowed
  budget with exponential backoff rather than forever; the budget returns only
  after a document has run without interruption for the stable-run threshold.
  Committed host state (properties, fps, pause) is replayed in full on every new
  document, so a reload after a crash restores the page.
- **Host state in the inspector.** Each display reports loading, ready or failed. A
  failed live Web page offers **Retry wallpaper**; project validation and file-scan
  failures show their error without a retry that cannot reload a page, so fix the
  project and refresh or reapply it. Late callbacks from a replaced surface are
  ignored, and the host echoes the bridge's startup revision only after loading
  finishes or fails, so accepting an assignment does not imply ready content.
- **Library refresh** checks active project file identities on a background actor.
  Replacing HTML or resources at the same path reloads the page even when an
  intermediate empty assignment was coalesced away; an unchanged revision keeps the
  existing document.
- **Mouse input** (`WebWallpaperMouseForwarder`): the windows stay mouse-transparent
  and nothing is consumed, so no Accessibility or Input Monitoring grant is needed.
  The global `NSEvent` monitor exists only while at least one page is loaded and not
  host-suspended (`WebWallpaperHost.refreshPointerMonitor`).
  `WebWallpaperMouseRouting` forwards events only while the window the system would
  hit is below layer 0 (Finder's desktop, the system wallpaper, widgets), keeps a
  forwarded press's drags and release, and sends one exit when the pointer leaves
  the desktop. The hit window is the one the window server recorded in the event
  (`mouseEventWindowUnderMousePointer`), so routing makes no window-server call per
  move: a synchronous per-move query stalled the main thread during Show Desktop
  and froze the page. Only a press or scroll without the field still asks; a move
  without it is dropped. Events are rebuilt in wallpaper-window coordinates (copying
  `CGEvent` for scroll wheel and middle/extra mouse buttons so `buttonNumber` is
  preserved) and replayed through the responder methods. Hover has no public entry point on
  `WKWebView`, so it uses `_simulateMouseMove:`/`_simulateMouseExit:` when the
  running WebKit responds to them, and `WebWallpaperWindow` reports `isKeyWindow` as
  true because WebKit hit-tests hover only for active windows (it still cannot
  become key, so keyboard focus is never taken). The host script cancels
  `contextmenu` defaults so WebKit's own menu never opens, and prevents native
  page drags (`WebWallpaperProtocol.noDragScript`, in every frame of every web
  surface): the events belong to Finder, so a drag WebKit started from an image,
  link or selection would drop a copy onto the desktop and break Finder's
  selection rectangle. The script sets `-webkit-user-drag: none !important` on
  light-DOM elements, both in an adopted sheet and in a `<style>` element on the
  root, so a page that assigns `document.adoptedStyleSheets` to its own sheets
  keeps the rule. The root sheet establishes an early cascade layer: important
  declarations in it outrank the page's later layers and unlayered rules, even
  more specific important selectors. If a response-header Content Security Policy
  blocks the root sheet, a document accessor retains the constructed guard sheet
  when the page assigns `adoptedStyleSheets`; native validation and replacement of
  the page's own sheets still work, and CSP is not relaxed. Ordinary images, links
  and `draggable` elements are then no longer drag sources, so WebKit never
  prepares their drags. This matters beyond the copy: WebKit empties the system drag
  pasteboard before it fires `dragstart`, so a press on a Finder icon over a page
  image used to wipe the icon's file from Finder's own drag, and the icon could
  not be dropped anywhere. Cancelling `dragstart` alone came too late for that.
  Pages therefore receive no `dragstart` (nor the other HTML drag-and-drop events)
  from those elements; mouse-driven dragging built on `mousedown`, `mousemove` and
  `mouseup` or pointer events is unaffected. For drags outside the stylesheet guard
  (see [Limits](#limits)), the script cancels `dragstart` in the capture phase
  before the page's handlers, which still see the event, but WebKit has already
  emptied the pasteboard by then.
  Moves are paced per window by `WebWallpaperMoveThrottle`, because a 1000 Hz mouse
  otherwise costs the main thread a rebuilt event and a WebKit hit test per report.
  The first move after a quiet stretch is delivered at once, moves inside the interval
  are held with only the newest kept, and one timer per window delivers it when the
  interval ends (`WebWallpaperMoveCoalescer`). The interval comes from the page
  (`WebWallpaperPage.pointerMoveInterval`): one over the rate the page draws at (60;
  the display's refresh for a page created to draw at it, or when that is below 60), or
  1/limit s when a frame-rate limit applies, with a floor of 10 a second. WebKit hands a
  page one pointer move per drawn frame, so a faster interval could not reach the page. A press, drag, release, scroll or exit first delivers the held move
  so a gesture never sees a stale pointer and an exit always follows the last move;
  removing the monitor drops anything held. `RuntimeCounters.pointerDelivered` counts
  deliveries, so it shows the reduction.
- `DesktopClickRevealPreference` (`App/Services/Desktop/`) reads and writes
  `com.apple.WindowManager EnableStandardClickToShowDesktop` for the Settings toggle.
- `WallpaperPresentationPolicy` counts both window classes when deciding whether a
  wallpaper pixel is visible; `DesktopWallpaperSync` asks a web surface for a
  `WKWebView` snapshot through the same poster request it sends to Metal layers.

## Audio response

Per wallpaper, off unless the user turns it on in the inspector's *General
configuration* (consent and capture are described in
[audio-response.md](audio-response.md)). The switch is consent to capture, not a
promise of delivery: the page receives nothing until it calls
`wallpaperRegisterAudioListener`, and a wallpaper that never asks stays silent
however the switch is left.

The panel reports this wallpaper's state from the running host: requesting a
connection, confirmed subscription, or successful delivery of a valid frame to its
JavaScript listener. A frame older than two seconds no longer counts as current
delivery. A failed subscription tells the user to toggle and retry; another
wallpaper's subscription never changes this one's status. With no running surface,
delivery stays unknown, and a page that has not registered a listener is reported
separately.

The listener receives a 128-float array: indices 0–63 the left channel, 64–127 the
right, low index first within a channel. Delivery is capped at 30 Hz, skips
generations the analyser did not recompute (the exception is silence, below), and
happens only while the page has a registered listener, the user has audio response
enabled for that wallpaper, and the page is not suspended. One shared poller (`WebWallpaperAudioPump`) serves every
display and does not exist while nothing is subscribed; the system capture tap is
opened and closed from that same demand, and a page counts as a consumer only once
it has subscribed. Mute and volume do not affect it: a silenced wallpaper still
analyses what the system is playing. Values are clamped to 0.0–1.0 by the renderer's
spectrum entry point (`owe_audio_current_spectrum_128`); the official protocol says
values may occasionally exceed 1.0 and tells pages to clamp themselves, so this is a
documented deviation. How the spectrum is computed is in
[audio-response.md](audio-response.md#what-wallpapers-receive).

**A listener with Audio response off.** Wallpaper Engine calls a page's audio listener on its
cadence whether or not anything plays, and pages are written for that: a visualiser that turns
its lights or its idle animation on only once its listener has been called stayed dark here,
because with the setting off nothing reached the listener at all. A registered listener that
no audio reaches is therefore called with silence, 128 zeros, once a second while the page
plays (not while it is paused or suspended), the spacing below; nothing is captured for it, no
tap opens, and **Audio and media status** does not count it as delivery. With the setting on,
the audio pump feeds the page, silence included, and this stays off. The lock screen feeds a
subscribed page the same way ([lock screen](lock-screen.md)).

**Silence.** When the sound stops, the analyser publishes one all-zero spectrum and
then no more, so a visualizer that smooths in its callback would freeze part-way
through its decay. The pump therefore repeats an all-zero spectrum
(`WebWallpaperSilenceCadence`): on every poll for 1.5 s after the last new spectrum
(at most 45 extra calls, enough for a decay to finish), then once a second until sound
returns, the pages leave, or the wallpaper is paused or suspended. The one-second beat
also gives a page that starts listening during silence its first frame within a
second. Only exactly-zero spectra repeat, because the renderer maps everything at or
below -48 dB to 0; a spectrum with signal is delivered once, never replayed. While the
repeats flow, **Audio and media status** keeps saying the page is receiving frames:
they are valid frames, and the status counts a frame as current for two seconds. If the
capture tap keeps delivering silent audio, the analyser produces a new all-zero
spectrum on every cycle and nothing changes. Whether Wallpaper Engine keeps calling a
listener through silence is not documented (its page says about 30 callbacks per second
and says nothing about silence), so parity is claimed only for pages that smooth per
callback.

## Media integration

On by default, per wallpaper; saved choices are preserved, and a page whose
wallpaper never saved one is told the setting is on. Web pages register
`wallpaperRegisterMedia*` listeners as above. The now-playing source is shared through `DesktopMediaSession`
and also feeds Scene wallpapers that have the same toggle on; sources, lifetime and
lock-screen policy are in [media-integration.md](media-integration.md).

The status listener describes the user's setting, independently of provider
availability. With integration enabled but no data, properties are empty, playback
is stopped and there is no timeline. An empty thumbnail string clears the previous
cover. Pages must tolerate absent metadata and timelines.

## User-selected files and folders

`file` and `directory` properties let the user give a page a picture, a clip or a folder of
them from anywhere on disk. The app keeps its own copy and stages it where WebKit lets the
page read it; the storage, the value the page receives, folder watching and the inspector
control are in [user-files.md](user-files.md).

## Page sound

Mute, Volume and ducking reach both HTML media elements and realtime Web Audio,
independently of Audio response. `WebWallpaperAudioOutput` resolves WebKit's native
interfaces at runtime and coordinates them with an injected WebAudio master gain stage
(`Shared/WebWallpaperAudioGain.swift`):

- `WKPageSetMediaVolume` scales HTML `<audio>` / `<video>` elements by the effective
  volume (`muted ? 0 : volume * duckingGain`).
- `_setPageMuted:` with only the audio bit controls whole-page mute. Zero effective volume
  also mutes the page; neither control pauses media timelines or disables system-audio
  analysis.
- A document-start `WKUserScript` (`WebWallpaperAudioGain`) wraps `window.AudioContext`
  and `window.webkitAudioContext` in every frame so nodes connecting to `ctx.destination`
  route transparently through an internal master `GainNode` controlled by
  `window.__mweAudioGain`. Initial gain is seeded at document start so audio created before
  `didFinish` starts at the committed level, and `WebWallpaperAudioOutput` evaluates a live
  update only when the effective volume (or host media-volume availability) actually
  changes — zero polling and zero timers.
- **`OfflineAudioContext` exclusion:** `window.OfflineAudioContext` and
  `window.webkitOfflineAudioContext` are never wrapped, tracked or attenuated, so offline
  waveform synthesis and audio decoding remain unmodified.
- **Preventing $v^2$ double-attenuation on `createMediaElementSource()`:** because
  `WKPageSetMediaVolume` already scales HTML media elements by $v$, routing a
  `MediaElementAudioSourceNode` (or a chain fed purely by one, regardless of connection
  order) through a master `GainNode` at gain $v$ would attenuate it to $v \times v = v^2$.
  `WebWallpaperAudioGain` intercepts `createMediaElementSource()` (and recognizes
  `MediaElementAudioSourceNode` instances) and routes pure media-element chains through an
  internal `mediaBypassGain` set to `1` whenever $v > 0$ ($v \times 1 = v$, so $v = 0.5$
  yields $0.5$, not $0.25$) and `0` when $v = 0$ (hard silence on mute or zero volume). If
  `WKPageSetMediaVolume` is unavailable, `mediaBypassGain` falls back to $v$ directly.
- The official general-property payload remains `fps`, not an invented `volume` protocol,
  and pages continue loading from `file://` without `WKURLSchemeHandler`.

User mute and temporary app/Focus/other-audio mute compose in the existing bridge
configuration; ending a rule does not clear user mute. The gain other-app audio or a
covered desktop applies under **Reduce volume** ([Playback](performance.md#playback))
arrives as a lower Volume in the same descriptor (and may also be supplied directly via
`duckingGain`), so it reaches both media elements and realtime Web Audio; a level of 0%
mutes the page as zero Volume does. Mirrored pages elect one presenting audible owner per
actual source assignment (`MirrorAudioOwnership`, which native video follows too);
independent assignments of the same project stay independent, and a hidden owner hands
off to a visible mirror without duplicate sound.

Whenever the host suspends a page (a pause, or a display no pixel can reach), its
WebAudio stops rendering as well as going quiet: suspending media playback moves every
`AudioContext` of the page to WebKit's `interrupted` state, and lifting it gives each
context back the state the page left it in, so one the page had suspended itself stays
suspended (`WebWallpaperSuspensionTests`). The host does not track contexts itself.

These are private WebKit interfaces and may be unavailable on another macOS version.
**Audio and media status** in the inspector reports the observed availability and
never substitutes Pause for an unavailable mute.

## Limits

- Keyboard input is not forwarded; the wallpaper window never becomes key.
- Pointer events are mirrored, not captured: Finder still selects icons and
  rubber-bands, and a click on an icon reaches the page too.
- The native drag guard is not a security boundary. Existing text selections,
  shadow-tree content and inline `-webkit-user-drag: element !important` declarations
  can still begin a drag and empty Finder's drag pasteboard before `dragstart` is
  cancelled. A page can also defeat the styles by removing both copies; with the
  root sheet blocked by CSP, in-place edits to the adopted-sheet array bypass the
  assignment accessor. With only the adopted copy, a prior page cascade layer can
  outrank it. These cases still need a different native-drag solution; ordinary
  still-image pages do not use them.
- A page sees at most one pointer move per frame it draws. Below a fast display's
  full refresh, WebKit's own cadence near 60 fps applies (60 on a 120 Hz display,
  whatever rate between 60 and 120 is chosen). A page that cannot keep up, such as
  a heavy WebGL scene on a slower GPU, slows its pointer with its frames.
- The frame-rate limit is enforced on `requestAnimationFrame` of the main frame
  only. `setInterval` and `setTimeout` loops, video frame callbacks, CSS and Web
  Animations, workers and subframes run at their own pace, and a page that
  interpolates by frame count rather than by time may judder at 30. The effective
  cadence snaps to the display's: 30 on a 60 Hz cadence is exactly every second
  frame, 40 averages 40 with uneven spacing.
- The [device-pixel layout](#device-pixel-layout) zooms the page; `matchMedia` resolution
  queries (`(resolution: 1dppx)`, `-webkit-min-device-pixel-ratio`) still answer the
  display's own density, subframes see the display's `screen` in points, and a page that
  sized itself for a smaller viewport has its fixed-size parts as small as Wallpaper Engine
  draws them on a display with as many pixels.
- The render scale only helps a page that sizes its canvases or WebGL buffers from
  `devicePixelRatio` and reads it again on `resize`. A page that reads the ratio
  once at start keeps full resolution until it reloads, `matchMedia` resolution
  queries and subframes see the display's own ratio, and a page that mixes the
  ratio into CSS pixel math can lay out differently at a lower scale. The image
  softens by design, like a scene's.
- The `fetch`/`XMLHttpRequest` fixes for project files reach the page and every frame
  it embeds, not web workers: a `fetch` made inside a worker still gets WebKit's
  status 0 and no `Content-Type` for a local file.
- [Idle callbacks](#idle-callbacks) cannot see frames: Chromium ends an idle period at the
  next frame of a page that animates, but here every period lasts 50 ms, so a page that
  fills `timeRemaining()` with work while it animates can hold back a frame for that long.
- The [Windows font names](#windows-fonts) are a table of the families the local wallpapers
  name, not every Windows font. The generic families (`sans-serif`, `monospace`, `system-ui`),
  which differ between Chromium on Windows and WebKit, and the real fonts' line metrics
  (`ascent-override` and its siblings, whose support in the shipped WebKit is not
  established) are not matched, so a stand-in's lines can stand a little apart from the
  real font's. A page that ships only a regular face under a Windows name and asks for bold
  draws the stand-in's bold, since the script's heavy face matches that weight better than
  the page's one face does. Only the digit advance of the Latin fonts is fitted, so a heading
  in one is a few percent off; no frame of Wallpaper Engine's of a Latin interface font was
  compared. The Chinese families were checked in a page, canvas text at weight 900 equal to
  PingFang SC Semibold, and PingFang SC, Kaiti SC and the Hiragino faces are downloadable
  system assets that a Mac may not have (the alias then does nothing).
- Inspection covers the desktop pages and the live preview only. The screen saver
  and the lock-screen extension are never attachable through this setting, and an inspected page's JavaScript is open to anyone using this Mac's
  Safari while it is on.
- **A page's `<video>` is colour-managed by WebKit; Wallpaper Engine's Chromium shows the
  decoded values as sRGB.** WebKit passes the stream's colour tags to CoreVideo and the
  system converts them to the display's colour space. A stream that is untagged or tagged
  BT.709 has its transfer curve read as gamma 1.96 and shown through sRGB's 2.2, so
  mid-tones come out lighter: on a limited-range ten-step grey ramp 80 reads 90, 110 reads
  120 and 160 reads 169 while black and white stay, a mean error of 6.5 levels. An
  untagged VP8 WebM is also decoded with BT.601 coefficients (skin 200/150/120 reads
  199/157/132); untagged H.264, HEVC and VP9 use BT.709. The same clip tagged with the
  sRGB transfer, BT.709 primaries and BT.709 matrix reads back as the decoded values
  (mean error 0.9) for VP8, VP9, H.264 and HEVC, which is what Wallpaper Engine's frame
  matches. In an MP4 the `colr` box and the H.264 VUI each work alone, and `colr` wins
  when they disagree. A project's files are loaded straight from disk, so the host cannot
  retag them, and it applies no compensation: a filter on the `<video>` would be a
  full-resolution software pass for every frame (about 160 ms more per 3456 x 1944
  snapshot, 60 ms at 1920 x 1080) and would have to know each stream's tags to undo
  them. Measured on offscreen snapshots; see [Verification](#verification) for what was not.
- When a single intermediate Web Audio bus mixes both a `MediaElementAudioSourceNode` and a
  pure Web Audio generator (`OscillatorNode`, `AudioBufferSourceNode`) before connecting to
  `ctx.destination`, the shared bus routes through `masterGain` so pure Web Audio never
  leaks unattenuated (pure media-element chains route through `mediaBypassGain` with exact
  linear gain $v$). Whole-page Mute still applies where WebKit exposes it.

## Verification

The page host is tested against a real offscreen `WKWebView` with no desktop window
(`Tests/Unit/WebWallpaper/`: module loading, late-listener replay, a listener
re-assigned on every render, local request
metadata in the page and in iframe, `srcdoc` and script-created frames, pause
composition, suspension by presentation and by pause with its
first-frame grace and edits shown while paused, navigation lockdown, forwarded pointer events,
computed drag-source styles in the page and subframes, page stylesheet overrides,
adopted-sheet replacement under response-header CSP (`WebWallpaperDragGuardTests`), mouse routing
policy and move pacing, changed-only property delivery, frame pacing against a fake display
cadence and in a real page with the rate a slow or full-refresh page draws at, the page
rebuilt when a frame rate crosses a fast display's refresh with its render scale, pause,
limit and pointer rate carried over, render scale on `devicePixelRatio` including the
resize rebuild of a canvas page, the audio pump with its silence cadence on a
hand-moved clock, the inspection switch on running, new and preview pages,
`WebWallpaperAudioGainTests` (realtime `AudioContext` master `GainNode` routing,
`OfflineAudioContext` exclusion and unmodified rendering, `createMediaElementSource()`
anti-$v^2$ bypass across direct, chained and reverse-wired graphs, and zero-polling live
volume/mute/ducking push on change only), `WebWallpaperDeviceLayoutTests` (a page in a window is laid out in its display's device pixels
from its first line with `screen` in device pixels, a scale change relays out the running
document without a reload and 1 restores WebKit's own `screen`, a reload starts at the
committed scale), the silence a listener with Audio response off hears
(`WebWallpaperAuthorAPITests`), `WebWallpaperIdleCallbackTests` (a page that asks for an idle callback before its first
frame gets to its frame, a self-repeating callback runs once per 50 ms period, order,
cancellation, a throwing callback and the timeout, a native function kept, and every frame
of every surface given the script), `WebWallpaperErrorStackTests` (a logger built at start-up
that reads its caller off the fifth stack line starts, V8's header and frame lines, types,
`cause`, the frame limit, `captureStackTrace` and assignment unchanged, one install per
document, every frame of every surface given the script), and `WebWallpaperFontAliasTests`: SimHei and Microsoft YaHei draw their Han in PingFang SC
and not Songti, Segoe UI's digits are PT Sans's at 98.7 percent and the four Latin fonts have the
real fonts' digit advance, a page's own `@font-face` of the same name wins, the style comes first in the
document, subframes get it, an https document does not, and every surface's user scripts hold it) and the bridge contract in
`Renderer/Bridge/src/tests/` (`apply_options.rs`,
`quality_settings.rs`, `web_audio_media.rs`, `web_property_definitions.rs`); file and directory properties are
covered under [user files](user-files.md#verification), and the domain inventory is in
coverage. The held picture over a replacement page is covered
there with a fake window, and the wait for its first committed frame in
`WebWallpaperFrameConfirmationTests`; how much of a real project's picture that frame shows,
and how long the system picture shows while a page's window is replaced, need
an authorized desktop run, listed in manual smoke.
Stage Manager's desktop/panel click transitions need the visible-frame check in
manual smoke:
the page can continue receiving animation callbacks while its visible picture is
frozen. Callback timing alone is not evidence of smooth presentation.
`WebWallpaperWindowCompositionTests` reads the policy accepted by WindowServer
for an unordered, asset-free web window, including after AppKit's live-resize
cycle, and checks that applying it preserves other window tags. It also reads
the Metal background image queue to distinguish a submitted frame from an
empty layer, verifies that resizing preserves its 1×1 backing and web-view
layout, keeps it during page suspension and resume, and checks that the page
still attaches over black when Metal is unavailable. It never opens a desktop window and does not claim to observe
visible transition frames.
Show Desktop and Space transition smoothness,
real hover and window-server routing on a desktop, how flicks and parallax pages feel
with a real high-rate mouse, that the hover exit still lands after the last move,
audible output and mirror audio handoff need an authorized manual run. So do judder on pages that interpolate by
frame count at 30 fps, the real CPU and GPU change of a Low-preset web wallpaper
(`scripts/power_benchmark.py`), and whether WebKit really caps `requestAnimationFrame`
near 60 on a ProMotion display (measured for pointer moves and a page's own loop when
full-refresh pages were added, not for the pacer on a limit set on such a page), as
does a pass over real Workshop pages from the
local corpus for any that assumed a full property
object on every edit. How soft a page looks at 75% and 50%, the real GPU and
WebContent savings on WebGL, Spine and three.js pages (an A/B with
`scripts/power_benchmark.py`), pages that read `devicePixelRatio` once, and pages
that mix it into CSS pixel math also need an authorized desktop run. So does a real
smoothing visualizer (bars that decay per callback) after the system audio stops, and
a comparison with Wallpaper Engine's own behavior in silence if a Windows reference is
ever available. Whether the on-screen compositor lifts a page's `<video>` the way the
offscreen snapshot does (see Limits), and what the native video player's `AVPlayerLayer`
does with the same clips, need an authorized desktop run. A real Workshop page that hosts
its player in an iframe needs an authorized
desktop run, as does a page that makes its local requests from a worker. That
Safari's Develop menu lists a desktop wallpaper page and attaches to it in a release
build, and drops it again when the switch goes off, also needs one.
