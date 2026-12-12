# Wallpaper carousel

The wallpaper carousel is an overlay for picking a wallpaper without opening the control
panel: the wallpapers that can play as a row of slanted cards over a dimmed display, the
focused one wide in the middle and the others narrower, smaller and fainter the farther out
they are. Moving the focus slides the row; applying the focused card changes that display's
wallpaper and closes the overlay.

## The introduction after an update

The first launch of a version that has the carousel, by someone who updates from 1.18.2 or
older, opens a window that introduces it once
([feature introductions](updates.md#feature-introductions)): a picture of the row, what it
does, and **Set Up Shortcut**, which opens Settings → Keyboard shortcuts, or **Not now**. A
fresh install never sees it, and someone who crosses an older feature's introduction in the
same update sees that one instead: one window an update, the oldest.

## Opening it

- **Settings → Keyboard shortcuts → Wallpaper carousel** records a
  [global shortcut](automation.md#keyboard-shortcuts). None is set until recorded. Pressing it
  again while the carousel is open closes it.
- The menu bar menu has **Wallpaper Carousel** after Random Wallpaper, in each display's
  submenu with two or more displays
  ([the menu bar](control-panel.md#menu-bar-one-display-at-a-time)). It is left out while no
  installed wallpaper can play.

Both run `AutomationCommand.showCarousel`, which has no `wallpapermachine://` link and no
Shortcuts action: a web page or a script cannot cover a display.

The shortcut opens the carousel over the display under the pointer when that display can be
switched (enabled, connected and showing its own wallpaper), so the row appears where you are
looking; otherwise over the panel's target display, which the other shortcuts act on
(`WallpaperCarouselModel.display(underPointer:eligible:target:)`). A menu item opens it over
the display its submenu names. A pick is applied to the display the carousel is over.

Opening it does not bring the app forward. The overlay is a borderless, non-activating panel
(`WallpaperCarouselPanel`) above every window, the menu bar and the Dock, over a full-screen
app too; it takes the keyboard while it is open and gives it back when it closes. The menu
bar panel closes first.

## The row

By default, the row holds every installed wallpaper that can play, in library order, the order
Next Wallpaper follows. A wallpaper the app is holding back after a crash is left out, as Random
Wallpaper leaves it out; one excluded from rotation is shown, since picking it is your own
choice. It opens on the wallpaper the display shows, which wears a tick; a favorite wears its
heart. The focused card names its wallpaper. With no wallpaper that can play it says **No
wallpapers**.

Above the row, chips narrow it: **All wallpapers**, **Favorites** when any wallpaper that can
play is one, and each [local collection](control-panel.md#local-collections) that holds one.
With nothing to choose between there are no chips. A new scope keeps the focus on the
wallpaper it was on when the scope holds it, otherwise starts on what the display shows. A
scope that loses its last wallpaper while the carousel is open falls back to every wallpaper.

**Sort wallpapers** uses the Library's sort keys: name, type, favorites, file size, date
added, last used, most used and energy use. Pick **Ascending** or **Descending** to change
direction, or **Default** to restore library order. **Filter** has the Library's Show only,
type, age rating and genre options. Filters narrow the chosen scope: an empty result stays
empty, and **Filter → Clear filters** brings its cards back. The carousel remembers its sort
and filters independently of the Library; neither changes rotation order.

| Input | What it does |
| --- | --- |
| ← → | The previous or next card; the row stops at either end. |
| ⌥← ⌥→, Page Up, Page Down | Five cards at a time. |
| ⌘← ⌘→, Home, End | The first or last card. |
| ↑ ↓, Tab, ⇧Tab | The previous or next scope, wrapping around. |
| Return, Enter, Space | Applies the focused wallpaper and closes the overlay. |
| Esc | Closes the overlay and changes nothing. |
| Scrolling | A trackpad swipe moves a card for every 44 points; a wheel notch moves one. |
| Click | A card beside the focus takes it; the focused card is applied; a scope chip is chosen; anywhere else closes the overlay. |

The keys are read by position (`NSEvent.keyCode`), so they stay put whatever the keyboard
layout, and by the panel before anything inside it, so they work wherever the keyboard focus
is.

Applying closes the overlay first, then runs `AutomationCommand.apply` for the display, the
path a menu item's Recently used entry takes: it shares the display's slot in the command
queue, a playlist gives way to it, and a failure shows at the foot of the menu bar menu.
Applying the wallpaper the display already shows only closes the overlay.

The overlay also closes when it stops being the key window (a click in another app, ⌘Tab),
when the displays change, when the Space changes, when its display can no longer be switched
and when the app quits.

## Pictures

Once the focus rests on a card, it plays the animation from its local preview, if available.
Only the middle card animates. Moving the focus or closing the overlay releases it. With
Reduce Motion on, a single-frame preview, or an animation outside the Library's preview
budget, the card keeps its still. Browsing never starts a wallpaper renderer or plays audio
to animate a card.

That animation is the preview file itself, usually a small GIF, so it looks blurry at the
focused card's size even when the card has a sharp still. **Settings → General → Play animated
previews in the wallpaper carousel** (on by default, stored as
`WallpaperMachine.carouselAnimatedPreviews`, kept by a [backup](backup-restore.md) and cleared
by Reset all settings) turns it off: the focused card then loads no animation and keeps the
best still there is, chosen as below. The carousel reads the switch each time it opens.

A Workshop preview is limited to 1 MB, so most are 256 px GIFs, which the focused card would
stretch several times over. For a still, each card draws the best picture available:

1. **Its still**, when one was kept (`WallpaperStillStore`,
   `<support>/Cache/WallpaperStills/`): the wallpaper as it last looked on a desktop. Once a
   wallpaper has settled on a display, the app already reads back the renderer's final pixels
   for the [desktop picture](desktop-picture.md#when-a-poster-is-taken); that same settled
   poster (`DesktopWallpaperSync.onPosterSettled`), scaled down to at most 1600 px on its long
   side, is kept under the wallpaper's id. It costs no rendering of its own, only the scaling
   and one JPEG. A wallpaper gets a still the first time it settles on a desktop after this
   was added, and a new one whenever it settles looking different; the same poster settling
   again writes nothing.
2. **A picture from its own files**, for a wallpaper without a still whose files hold one,
   the first time the focus rests on it. The picture is kept as its still, which a later
   desktop poster replaces; the card shows the preview meanwhile and takes the still when it
   arrives.
   - A video: one frame read from the clip without playing it (`VideoPoster`, a tenth of the
     way in and at most 3 seconds, past a fade-in). A clip the system cannot decode (WebM)
     keeps its preview.
   - A still image, which is packaged as a web page around its picture (an image imported
     from disk, a page saved from pixiv): the picture that page shows, scaled down
     (`WallpaperStillStore.picture`). No page is loaded. Only a package the app made counts,
     recognised as everywhere else by its page being the app's own template unchanged
     (`StillImagePageUpgrade.inspect`); any other web wallpaper has no picture in its files.
     The still is the whole picture, without the wallpaper's Image fit, backdrop or
     placement, until a desktop poster shows it as drawn.
3. **Its preview file** otherwise. Where the focused card draws it at more than twice its
   size, `PreviewSmoother` blurs it slightly at its own size, which takes out the GIF's
   dither, and enlarges it with a Lanczos scale (at most 8 times). The picture reads as soft
   instead of grainy; it gains no detail.

A scene or a web page that was never on a desktop can be given a still without being put on
one: [rendering stills in the background](#rendering-stills-in-the-background) draws it out of
sight once, when the user allows that.

Stills outlive a launch and are forgotten when their wallpaper leaves the library; a library
that reads as empty, or whose drive is disconnected, forgets none. A still can be older than
the wallpaper's current look, after an update of its files or a change of its properties,
until the wallpaper next settles on a desktop. There are no stills while **Use the wallpaper
as the macOS desktop picture** is off or the animated lock screen holds the desktop picture,
since no poster is taken then; videos and still images still get their own picture, and
scenes and web pages their background rendering. While background rendering is off, a scene
or a web page that was never on a desktop keeps its preview.

`PanelImageSource.wallpaperStill` reads only a regular `.jpg` directly in the store's folder.

## Rendering stills in the background

Most wallpapers have only the small preview until they have been on a desktop. With the
user's go-ahead, `WallpaperStillBaker` gives each of them a still by drawing it out of sight
once.

**The question.** While wallpapers are left to render and the question was never answered,
the carousel itself asks, in a card under the row from the moment it opens: **Render sharper
previews for the wallpaper carousel?**, with how many wallpapers there are, about how long
they take (six seconds a wallpaper, in whole minutes) and that web wallpapers are drawn
without internet access. It is asked there, not in a window of its own, because that is where
the small previews it is about are in view. **Render Previews** starts it, and the card gives
way to the progress while the carousel stays open; **Not now** declines. Until one of them is
pressed the card is there each time the carousel opens. Either answer is final for the
question. **Settings → Library & Steam → Sharper previews → Render sharper previews in the
background** is the same choice as a switch, there whenever the mind changes; **Reset all
settings** forgets the answer, so the question comes again, and keeps the stills.

**What it does.** One wallpaper at a time, in library order: the wallpapers that can play, are
not held back after a crash and have no still. How one is drawn depends on its kind
(`AppDelegate.renderWallpaperStill`); the picture is kept unless the wallpaper got a still
meanwhile, and a desktop poster replaces it later. The desktop, its windows and the wallpapers
on it are not touched.

- **A video and a still image** give the picture [their own files hold](#pictures), as they
  do when the focus rests on them. Nothing is drawn.
- **A scene** is drawn off screen. `SceneStillRenderer` starts the private renderer the
  Preview window uses (`SceneWallpaperPreviewSurface`) in a view that is in no window, at
  1600 × 900, muted and with the wallpaper's saved properties; waits for its first frame (up
  to 45 seconds, for a scene that compiles shaders first); lets it play three more seconds,
  past an intro or a fade-in; and asks it for its final pixels as a desktop poster is asked
  for (`DesktopPosterGrab`). The renderer is then stopped and its shader cache, a temporary
  folder of its own, removed. A scene takes four to six seconds on an M-series Mac.
- **A web page** is drawn in a window nobody sees, and [off the network](#web-pages).

A wallpaper is tried once. One that fails to load, draws nothing in time, draws a blank frame
or, for a web page, asks for the network keeps its preview and is not rendered again by
itself; one that could not even be started (the shared scene resources are not installed yet,
the library cannot describe it, there is no display for a web page's window) is not counted as
tried and is left for the next launch; what was tried is remembered across launches and
forgotten when the wallpaper leaves the library. Once allowed, a wallpaper added later is
rendered when it arrives.

### Web pages

WebKit runs a page only while its window is on a screen. In a view without a window the
document is hidden: no animation frame is called, and a WebGL canvas or a video draws
nothing, so the snapshot is black or holds only the part of the page that needs no animation.
`WebStillRenderer` therefore loads the page the Preview window loads
(`WebWallpaperPreviewSurface`: muted, with storage of its own, no capture and no pop-up, the
wallpaper's saved properties) in `WebStillWindow`, which is on a screen and never seen: fully
transparent, under the desktop picture, on every Space, taking no click and no key, outside
the window menu, the window cycle and what assistive apps are offered. The page is laid out at
1920 × 1080 pixels, the size most web wallpapers are made for, runs five seconds after it has
loaded, and is asked for a snapshot as a desktop poster of a web wallpaper is
(`WKWebView.takeSnapshot`, which includes WebGL and video). The page and its window are gone
with the frame. A page takes a little over five seconds.

**Nothing is fetched.** The page runs because the app wants a picture of it, not because
anyone opened it, so it is kept off the network (`WebStillOffline`): a content rule list
blocks every load by `http`, `https`, `ws`, `wss` and `ftp`, whatever asks for it, and a script
at the start of each document takes WebRTC away, which a rule list does not reach. A page is
not loaded at all when the rules cannot be compiled. Rules are kept under
`<support>/Cache/WebStillRules/`.

A page that asked for something from the network is missing what it draws with (a library
from a CDN, a picture, a font), and nothing in its snapshot says so. It gives no still and
keeps its preview. Two witnesses tell: WebKit reports each load a rule list blocked to the
navigation delegate (`WebWallpaperPage.onLoadBlocked`, a delegate method without a public
counterpart), and the script notes the remote addresses the page's own code asks for (`fetch`,
`XMLHttpRequest`, `WebSocket`, `EventSource`, workers, `sendBeacon`) and names where it loads
from (elements with a source, style sheets and their imports, import maps). A link or an
address in a comment loads nothing and counts for nothing. The log names only the origin that
was asked for.

**What a still of a page cannot promise.** The page is as it looks five seconds after
loading, with no sound and no pointer. An audio visualiser shows its idle look, which can be
almost black (a frame that is black or one flat colour all over is not kept). A page with a
long intro, or one that waits for a click, gives a picture of that. Neither can be told from
the picture; the still is sharp and of the right wallpaper, and a desktop poster replaces it
once the wallpaper has been on a desktop.

**Progress and pausing.** While wallpapers are left, the row in Settings says how far the
rendering is (**Rendering: 12 of 77 wallpapers done.**) and has **Pause** or **Resume**;
the carousel shows the same line under the row of cards with a button that pauses it or lets
it go on, paused or not. A pause holds until it is resumed, across launches, and gives up the
wallpaper being drawn, which is drawn again afterwards. Turning the switch on takes a pause
off. Once nothing is left the row says **Rendering finished for all 77 wallpapers.**, which
is not a promise that each gave a picture, or how many wait for the next launch because they
could not be started in this one. On a display too short to hold the question under the row,
it moves up over the lower edge of the cards instead of off the screen.

**When it waits by itself.** Nothing is rendered while every wallpaper is paused (your own
Pause, which is often there to free the GPU), while the Mac is on battery (a UPS counts),
in Low Power Mode, or hot (a serious or critical thermal state), while nobody is at it (the
displays asleep, the session locked), or while the app starts or quits. The status names the
first of those the user can do something about, and rendering goes on when it ends
(`PowerSourceMonitor`, the system's power-state and thermal-state notifications and the
presentation policy's attendance; no timer polls for it).

**A wallpaper that brings the app down.** A scene's renderer runs inside the app, so a scene
that crashes it would do so at every launch. The wallpaper being rendered is written down first
(`WallpaperMachine.stillRenderingInProgress`) and cleared when it is done, on a pause and on
a clean quit; a quit that is called off lets rendering go on. Finding it at the next start means the last run ended mid-render: that
wallpaper counts as tried, and rendering starts paused until the user resumes it.

The answer, the pause and what was tried are local preferences
(`WallpaperMachine.stillRendering`, `…Paused`, `…Attempted`) and stay out of backups, since
they describe what this Mac spent its energy on.

## Cost

Nothing of the carousel exists while it is closed. Each opening builds a new
`WallpaperCarouselController`, panel and hosting view; closing stops the controller and lets
all three go, with the decoded pictures and the smoother's Core Image context.

- Only the cards the layout places are views: those that fit the display, one more beyond each
  edge so the next slides in, and at most 14 on either side (`WallpaperCarouselModel.layout`).
- Cards draw a wallpaper's still or, without one, the library's cached cover
  (`PanelImageSource.libraryCover`, at most 512 px), at one 512 px decode size so a card that
  takes the focus keeps the picture it has.
- Where the focused card is drawn larger than that, its best picture is decoded for the card's
  size once the focus has rested on it for 220 ms, so holding an arrow key decodes nothing,
  smooths nothing and reads no video on the way. A picture that cannot be read leaves the cover.
- Only the focused card animates, from its local preview file, once the focus has rested on
  it; with **Play animated previews in the wallpaper carousel** off or Reduce Motion on, none
  does. The wallpaper renderer is not involved in showing the carousel.
- A still is at most 1600 px and a few hundred kilobytes, one per wallpaper.
- Background rendering draws one wallpaper at a time (one private renderer, or one web page)
  and only with the user's go-ahead; it is the one part of this that costs GPU time, which is
  why it is asked for, shown and pausable.

The overlay fades in and out over 0.16 s and the row moves with a spring; Reduce Motion turns
both off.

## Verification

`WallpaperCarouselModelTests` covers the scopes, where the focus goes, the keys, scrolling as
whole cards, the display it opens over and the layout (the focused card centred, one gap
between parallel sides, cards smaller and fainter outwards, one card beyond each edge, the row
stopping at its ends, every display size). `WallpaperCarouselControllerTests` covers moving
and applying over a fixture source (the overlay closes before the apply, nothing is applied
for the wallpaper already shown, nothing acts before `start()` or after `stop()`), scopes,
following the stores only while open, closing when the display cannot be switched, cover
stamps and the focused card's full picture (a still preferred as cover and full picture, a
small preview smoothed, a video's still asked for once after the focus rests and taken when it
arrives), and its animation (played only once the focus settles, released when the focus
moves, none with Reduce Motion or with the switch off, which keeps the sharp still).
`PanelPreferencesTests`, `PanelGeneralSettingsTests`, `PanelSettingsResetTests` and
`WallpaperBackupPreferenceCatalogTests` cover the switch: on until turned off, kept across a
relaunch, cleared by Reset all settings and carried by a backup.
`WallpaperStillStoreTests` covers the stills (scaled down, one per wallpaper, an
unchanged poster not rewritten, kept across stores, forgotten with the wallpaper, a frame made
aside only filling an empty place, a video file read only from its own folder, a still image
giving the picture it shows and only from a page the app made),
`PreviewSmootherTests` the smoothing, `PanelImagePipelineTests` that a still is read only from
the store's folder, and `DesktopWallpaperTests` that only a settled poster is announced.
`WallpaperStillBakerTests` covers background rendering over a fake renderer (nothing before
the user allows it, every wallpaper once, in order and one at a time, one with a still
skipped, a failed one tried once across launches, a pause giving up the one being drawn, the
holds, the crash guard, a clean quit, the estimate), `WebStillRendererTests` a web page's still
over pages in a temporary folder (a page that paints only from animation frames is drawn, at
1920 × 1080; a page that loads a script, makes a request, maps a module or names a style
sheet's picture at a remote address gives no still, and the reason names only the origin; a
link and a comment load nothing; a blank frame is not kept; a cancelled still takes its window
down; the window is transparent, under the desktop, click-through and never key),
`PanelStillRenderingTests` the Settings
row and its status lines, `FeatureIntroductionTests` and `FeatureIntroWindowTests` the
introduction (who sees it, and that its words fit in every language). `WallpaperCarouselRenderTests` hosts the view
offscreen for what VoiceOver finds, checks a card's outline, the panel's configuration and
that it routes the keys. The menu item, the shortcut and the absence of a link are in
`StatusMenuModelTests`, `HotKeyPreferencesTests`, `PanelHotKeyActionsTests` and
`AutomationCommandTests`.

`SceneStillRenderer` itself has no automated test, since it needs a real scene and the shared
scene resources: it was run by hand against scenes of a real library, which gave sharp
1600 × 900 frames in 3.3 to 5.8 seconds each, and a cancelled render ended at once.
`WebStillRenderer` was also run against the eleven web pages of a real library, with their
default properties: nine gave a still in a little over five seconds each, one drew a blank
frame and one asked for a library from a CDN, and both of those kept their preview. Which
kind is drawn how (`AppDelegate.renderWallpaperStill`) has no automated test.

These tests never put the overlay on screen. They do not verify how the row looks or moves on
a real display, how a real desktop poster or a real clip's frame looks as a still, a whole library rendered in one go, the waits on a real change
of power source or thermal state, that the panel takes the keyboard over another app or a full-screen Space, a
real press of the shortcut, or which display the pointer is on.
