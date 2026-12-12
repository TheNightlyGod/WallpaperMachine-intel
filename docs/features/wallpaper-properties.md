# Wallpaper properties

What the inspector offers for one installed wallpaper beyond applying it: the live
preview window, the authored properties with their presets, image placement, the
compatibility check and the black-bar check. Selecting and applying a wallpaper, and the inspector's overall
layout, are in [control panel](control-panel.md#selection-versus-apply).

## Live preview

An installed scene, video or Web wallpaper has a **Preview** button overlaid on
its artwork in the inspector header (as well as **Preview wallpaper** in the
more menu and tile context menu). It opens one ordinary, resizable **Wallpaper
Preview** window; choosing another preview replaces that window's content. A
preview never applies to a display on its own, changes the panel's selection,
consumes a playback-history entry or saves options. It reads the current
property draft, including text still being edited, and the target display's
scaling options when it opens, and then follows the draft ([the preview follows
your edits](#the-preview-follows-your-edits)); **Reload** reads everything
again.

The window also offers an **Apply** button to commit any pending property edits
and apply the previewed wallpaper to its target display without leaving the
preview window. Keyboard shortcuts in the preview window cover `⌘R` to reload,
`Esc` to close, `Space` to play/pause and `M` to toggle mute; `Space` and `M`
are ignored while focus is inside a `WKWebView` or text field, and `Space` is
ignored while an AppKit button has keyboard focus.

The wallpaper is shown on a stage with the proportions of the target display, so a
portrait, ultrawide or 4:3 display previews with the layout and crop it will get
instead of a 16:9 frame. The stage is the largest box of that shape inside the
black area above the controls; a window dragged to another shape keeps the
proportions and shows bars. A scene's drawable and a page's `innerWidth` and
`innerHeight` are the stage's, so a scene's crop and a page's layout follow the
display's proportions. A new window opens at a size that fits the stage on the main screen's
visible area (at most 1000 points wide and never narrower than the control row
needs, with a portrait stage getting bars beside it); a window that is already open
keeps its size when another preview replaces its content, and only the stage
changes. A display that is not attached, or whose shape cannot be read, previews at
16:9. Shapes are limited to between 1:4 and 4:1. The stage reproduces the
display's proportions, not its resolution: a page sees the stage's size in points.

The window has its own **Play/Pause**, sound toggle and reload control, and every
new preview, including reload, starts muted. Scene and video rendering is capped
at 30 FPS or the effective lower limit when its inputs are read. Web pages receive
that FPS through the standard wallpaper host protocol, and below 60 the host holds
the page's `requestAnimationFrame` callbacks to it
([frame-rate limit](web-wallpapers.md#frame-rate-limit)); timers, video and CSS
animation are not limited. Hiding, covering or minimizing
the window, locking the session or sleeping the displays suspends it, and resuming
visibility preserves an explicit user pause. Closing the window cancels pending
preparation, removes file watchers and releases its renderer or WebKit page. A
superseded load cannot replace the newer preview. Load failures stay in the window
with their reason and a reload action; first-frame or page readiness has a
30-second budget while visible.

A scene preview uses a private Native Metal renderer attached to the window, and scene
hover, buttons and dragging are scoped to that view. A video preview plays with the app's own
players in the same view (AVFoundation for the containers macOS opens, the WebM player for WebM
and Matroska), never the scene engine; it follows the wallpaper's scaling mode but not its scale
factor or position, and a clip neither player can play is a failed preview with the reason. Web previews reuse the wallpaper
host protocol in a separate, nonpersistent website data store and support ordinary
in-window interaction; preview storage is discarded on close and is not the
desktop page's localStorage or signed-in session. File and directory properties
use the existing managed asset authorization and staging path
([user files](user-files.md)). Audio response and
system media information are unavailable in preview and the window says so;
page-initiated capture, dialogs, new windows and file pickers are declined; a Web
preview is refused if WebKit cannot establish whole-page mute; scene previews need
the shared scene resources, just as desktop scenes do. Per-wallpaper energy
ratings exclude the interval while a preview is open.

`WallpaperPreviewSession` owns the loading and playback lifecycle,
`WallpaperPreviewLoader` validates the installed paths, manifest and inputs, and
`WallpaperPreviewWindowController` exists only for an explicit preview action. The
bridge's read-only `wallpaper_preview` export keeps Web property scalar types and
never reconciles the desktop.

### The preview follows your edits

While the window is open, an edit to the wallpaper's properties shows in it without
reloading: a slider, a colour, a switch, a choice, **Restore default**, **Restore
all defaults**, **Revert** and a preset all change the draft, and the draft is what
the preview shows. Text goes live when it is committed (Return, or leaving the field),
not for each keystroke; text typed but not yet committed when the preview opened is
in it, and the first edit afterwards shows the committed text instead. The preview
window never touches a display, the saved options or the other previews; the desktop
follows the same edits only when [the Settings switch](#showing-edits-on-the-desktop)
is on.

The preview waits until the edits pause for 150 ms and then reads the draft once, so
a drag, a burst of edits and a preset each cost one update, and an edit that arrives
while one is being read queues one more. Nothing is read or sent while the window is
hidden, covered, minimized or the screen is locked: the draft is read once when the
window shows again, and the same holds for an edit made while the preview is still
loading, which is shown once the first frame has drawn. A paused preview takes the
change too, so it resumes current. A failure to show an update is logged (once per
distinct problem) and the preview keeps playing what it has; the next edit tries again.

A slider or a colour is also followed while it is being dragged, not only when it is
let go. The panel sends the value under the thumb (`previewProperty`, through
`DragStepPump`) at most every 100 ms and one at a time, as a Position slider does, and the window reads the draft with
that value on top (the `pending` list of the bridge's `wallpaper_preview`) as soon as it
has taken the step before, without the 150 ms wait an edit gets, which a drag would
never get to the end of. A step is not an edit: nothing becomes **Not applied**, dirty or
saved, and letting go of the control makes the edit that keeps the value. A step that
fails is ignored, and a key press or a VoiceOver adjustment, which changes the value at
once, shows no step before it is saved. The colour well opens the system colour panel,
whose dragging the inspector cannot see: each colour it reports is a step, its first one
waiting a turn, and the colour is saved once it has stayed the same for 350 ms or the
panel closes. How smoothly the desktop follows is checked on a desktop
(manual smoke).

A scene takes the whole property state through the renderer's
[live property edits](scene-rendering.md#live-property-edits), a Web page through
`applyUserProperties`, which hands the page only the properties whose value changed.
A video has no properties to follow. `PropertyPreviewScheduler` is the wait and
`LivePropertyPayload` decides what is sent; `BridgeStore.onPropertyDraftChanged` is
what tells the session that a wallpaper's draft changed (after an edit, a chosen file,
a restore, a revert or an apply) and `BridgeStore.onPropertyDragged` what tells it of
each step of a drag.

What a preview reads only while it loads does not follow. A picture or file a
property picks (a texture, a file, a folder) keeps the value the preview started with,
and while the draft picks another the window's status line says **Reload preview to
show the picture or files you chose.** and highlights the **Reload** button in the
accent colour; picking the original again clears both.
**Reload** starts over from the draft, which is also how the scale factor,
which the preview reads once, is shown. Two scene readers decide while the scene
loads as well, an effect that a switch or choice builds or leaves out and a texture
a property picks for a material: they stay as the scene loaded them and the window
gives no note for them (the renderer logs the held names once), so **Reload**
shows those. Apply changes is unchanged: it reloads the wallpaper from the saved options.

## Properties

The inspector's compact **General configuration** section holds **Mute this
wallpaper** (shown on and locked while [Mute all wallpapers](performance.md#playback)
is on), volume,
[Audio response](audio-response.md), and media integration. **Audio and media
status** expands to show their explanations and delivery status. The presets and
**Wallpaper properties** follow, with the wallpaper's authored controls in their
original order. **Displays** comes next with per-display playback configuration,
open when the wallpaper is on a display and collapsed otherwise, then **Collections**
and, for a scene or a video, [**Wallpaper Engine options**](#wallpaper-engine-options).
The mute and volume here are the wallpaper's defaults. **Settings → Displays**
can save either field separately for each independent display using that wallpaper;
only fields without such a choice inherit later changes to the defaults.
**Mute all wallpapers** still silences every display. Audio response and media
integration remain per-wallpaper choices. See [sound output](performance.md#video-playback).
Each display has its own card. The only display's card starts open. Beside another display,
each card starts collapsed under a one-line summary: its scaling mode, with the scale factor
when it is not 1; its frame rate, or the limit that holds it below that rate (none for a clip
the native video player plays at its own rate); **Disabled** for a display that does not play
the wallpaper. While its scale factor or **Enabled** switch waits for **Apply changes**, the
card shows the **Not applied** mark under the summary, apart from it, so a summary cut short
never hides it. Such a card starts open when the wallpaper is selected, and a card opens by
itself when one of its values is staged later, from the **Black bars** card for one.
A display's **Scale factor** says what it does in its help, on its name and on the number
itself, as the same row in **Settings › Displays** does in its note: it zooms the wallpaper
after the scaling mode, 1 keeping its size, more than 1 enlarging it and cropping the edges,
less than 1 shrinking it.
Under the field, the **Scale percentage** slider sets the same factor as a whole percentage
from 10% to 100%, to shrink the wallpaper below the size its scaling mode gives it (80% is a
factor of 0.8); the [position sliders](#display-position) then place it. The factor is sent
when the thumb is released, or at each keyboard step, and waits for **Apply changes** like a
typed one, and the field shows it at once. The row stays usable while a factor is on its way,
and the value chosen last is the one that stays. A factor above 1 holds the thumb at 100% and
the field keeps the exact number; letting the thumb go where it already was changes nothing.
A web page always fills its window, so a web wallpaper's card has the field but no slider.
**Settings › Displays** has the same slider under its **Scale factor** row, for every display
whose playback can be adjusted. Like that page's other playback rows it does not wait: the
factor is applied when the thumb is released or at each keyboard step, together with anything
else of that wallpaper still waiting for **Apply changes**. An arrow key moves either slider
one percent. The [menu bar panel](control-panel.md#menu-bar-panel) offers the slider and the
**Scaling mode** menu for the display it shows, for a scene or a video, and applies them the
same way; with no field beside it, its readout gives a factor above 1 as its own percentage.
General, display and property disclosures keep their state while the same
wallpaper stays selected; another wallpaper starts at the top with its sections at their
defaults.

Property rows place the label on the left and the checkbox, slider/value, combo
menu or color swatch on the right; text and file editors use the full width below
the label. A reset icon appears on hover, keyboard focus, or a modified row and
restores that property's default. Checkboxes use the author's name directly.

A slider with `"fraction": false` in `project.json` defaults to steps of 1 and
zero decimal places, so a slider used as an image index advances by whole numbers.
When `fraction` is omitted or `true`, the defaults remain 0.01 and two decimal
places. An authored `step` or `precision` overrides its own default. A previously
saved value stays as it was until the slider is edited or reset.

Recognized Wallpaper Engine label tokens (brightness, position, default, and
similar built-in vocabulary) are localized rather than displayed as `ui_editor_…`
identifiers. A built-in token without such a phrase is shown as sentence-cased
English words, never as the identifier: the `ui_` prefix, the editor-area words
that begin it (`editor`, `properties`, `effect`, `context`, `menu` and similar) and
a trailing `title`, `label` or `text` are dropped, so `ui_editor_effect_opacity_title`
reads **Opacity**. The same applies to a combo choice. Only a label or choice that
is exactly such a token (surrounding space ignored, at most 96 characters) is
rewritten; author prose that merely mentions one is left alone, and the stored
label and the choice's value are unchanged. The words are English, and the panel
translates them whenever the same phrase is already a catalog entry.

A wallpaper may carry its own translations in `general.localization`: a table per
Wallpaper Engine language code (`en-us`, `zh-chs`, `zh-cht`, `ja-jp`, `ko-kr`, `pt-br`…) that maps
the `ui_…` tokens its labels and combo options use to text. A label or combo
option that is exactly one of those tokens (surrounding spaces ignored) shows the
text from the app's language, then from `en-us`, and otherwise stays as the author
wrote it, so a token missing from every table is left to the built-in vocabulary
above. Text that only mentions a token is never rewritten, and a translated value
passes through the same label sanitiser as any other label. Titles and
descriptions are not translated. The tables come from downloaded projects and are
bounded (64 languages, 4,096 tokens each, 2 KiB per text, 1 MiB overall); anything
beyond the bounds or not text is ignored without failing the wallpaper. The app
sends its language to the bridge at launch and whenever the language changes, and
the open inspector relabels at once without reloading the wallpaper or touching
pending edits.

Authors use HTML labels as a layout surface. `PropertyLabelDocument`
(`App/Views/ControlPanel/Inspector/`) parses them as data, the way a browser would
repair broken markup, and keeps a small presentation allowlist: headings, paragraphs,
line breaks, lists, emphasis, sizes, font colors (hex values and common names),
centered content, dividers, links and images; `PropertyLabelView` draws the result as
attributed text, rules and registered images. Author scripts, styles, embedded
documents and form controls are dropped with their contents, other unknown elements
keep only their text, and the source, the number of nodes and the depth are bounded.
Plain labels remain available for accessibility and native file pickers. An empty text property is omitted; a control without a
readable name uses **Unnamed option**, never the editor's markup-derived id.

A `group` record is a section heading for the controls after it, so it is shown
as a heading with a rule above it (marked as a heading for VoiceOver) rather
than as muted description text, at the size of the inspector's card titles and a Settings
group's title. It takes the same sanitised label as any other and is omitted when
it has no words. A textual heading with rows beneath it folds its subgroup away
on click; rows before the first heading remain always visible, decorative
headings (rules or image-only dividers) and empty headings stay static, and
scrolling to a newly edited row automatically expands a collapsed subgroup.

When a wallpaper defines more than 10 editable author properties, the top of
**Wallpaper properties** also shows a search field (**Filter properties**) and a
**Modified (N)** filter chip (matching properties changed from their default or
holding pending unapplied edits); matching subgroups expand while a filter is
active.

Author artwork is loaded only for the image addresses the label registered, as a
`PanelImageSource.propertyImage` the panel's image pipeline checks again before it
reads anything. `PropertyImageCache` fetches HTTPS raster images natively from the
allowlisted image CDNs (`i.ibb.co`, `i.imgur.com`, the supported Steam image hosts
and QQ's photo-store hosts), rechecks redirects, and rejects credentials, custom
ports, unregistered addresses, oversized images and non-raster content. PNG
transparency and GIF animation are preserved, and repeated dividers share a
bounded in-memory cache. At most four author-image transfers run across all hosts;
a URL's load is shared by its consumers and cancelled when the last one goes away.
Other image hosts are omitted (alt text is retained). Images remain author-hosted,
need network access on a cache miss and are not copied into the app bundle.
Supported author links use the panel's external-link allowlist (`ExternalLink`),
including Bilibili profile/article pages, and open only when clicked; unsupported
links keep their text without a clickable action. A link is part of the label's text
(VoiceOver's rotor reaches it), not a separate keyboard stop.

An authored visibility rule decides whether a property is listed, and the
bridge re-evaluates it after every draft edit. A rule may combine property
checks (`a.value`, `a.value == 3`, with `==`, `===`, `!=`, `!==`, `>`, `>=`, `<`
and `<=`) with `&&`, `||`, `!` and parentheses; use the constants `true` and
`false`; compare against numbers, booleans or text in either kind of quotes; and
test a list such as `[3, 4, 5].includes(a.value)`. A rule using anything else, or
longer, more deeply nested or more heavily listed than the parser's fixed bounds,
is unreadable and leaves its property visible rather than hiding a control the
author may have meant to show. Each library refresh writes one app-log line per
wallpaper naming how many of its rules could not be read. A property hidden by a
rule is only left out of the panel's list. The bridge still reports it, not
enabled and with its current value, so the value (or its authored default) still
feeds other rules and the renderer and a preset can still name it. These rules
only choose which rows the panel lists: a scene layer or effect whose visibility is
bound to a property follows its value whether or not a rule hides the row, and the
scene file alone says what a value switches on or off ([scene
rendering](scene-rendering.md)). The rules are evaluated when the panel's property
list is built, never per frame, and the scene resolves its bindings when it loads
and on a property change. A rule that is always false, such as a bare `false`,
hides its property for good, as Wallpaper Engine does. A setting bound to a
property the wallpaper never declares keeps its own authored value, with or
without a `condition`, until a property document supplies that name.

Audio, scaling mode, position and frame rate take effect immediately. Everything
else is pending until committed:

- **Apply changes** (`⌘S`) saves pending properties, Wallpaper Engine options, and a
  display's scaling factor and **Enabled** switch.
- **Revert** discards pending changes.

Both sit in a footer under the inspector that is drawn only while something is pending,
with a line saying so and repeating which settings take effect immediately; while it is
drawn, **Apply changes** is the inspector's accent button in place of **Apply wallpaper**
([control panel](control-panel.md#selection-versus-apply)). The footer comes in over the
bottom of the inspector: the row whose edit brings it in is scrolled clear of it, and it takes
clicks only once a double click's interval has passed, so the second click of a double click
never lands on **Revert** or **Apply changes**. Once either has done its work and the footer
goes, VoiceOver says **Changes applied.** or **Changes reverted.**, and the keyboard or
VoiceOver focus the button held moves to **Apply wallpaper**.

Unsubmitted text stays with its wallpaper when navigating between pages. Two localized
flags sit outside a control's author-provided label, in one slot:

- **Not applied** (an outline with a dot; its help says Apply changes saves it and Revert
  undoes it) while the value differs from the saved one: a pending edit, text not yet
  sent or a value on its way, including an edit back to the default. It goes once Apply
  changes or Revert has run.
- **Modified** (a filled pill) otherwise, while the value differs from the author's
  default, saved or not; Reset clears it once the property is back at its default.

The slot keeps the wider of the two flags' widths, so a control never moves from beside
its label to under it as a flag comes, goes or changes. The bridge reports both readings
per row (`dirty` for the default, `staged` for the saved value). A display card says
**Not applied** under its name while its scaling factor or **Enabled** switch is pending;
the bridge reports that per display, not per setting.

**Restore all defaults**, a link at the top of the **Wallpaper properties** card, under
the presets, stages
the authored default of every property at once instead of one reset icon at a
time. It is pending like any other edit, so the restored rows say **Not applied**: **Apply
changes** keeps it and **Revert** brings back every value and **Modified** flag. It also drops text not yet sent and
values behind a rule that currently hides their property, but not display
settings, audio or presets. A chosen file or folder is left alone, because it is
saved the moment it is picked; each keeps its own **Clear**. The link is disabled
while nothing but such files and folders differs from the defaults and no text is
waiting, and while the wallpaper cannot be rendered. A modified value behind a
rule that currently hides its property counts as a difference, since it still
reaches the wallpaper, so the link is enabled for it even though no row shows it.

A `scenetexture` property's image picker fills the material slot that names it, so
a wallpaper built around "choose your own picture" shows the picture. The choice
takes effect on **Apply changes**, which reloads the scene; the picker stores the
path, not a copy, so moving or deleting the file leaves that slot on the artwork
the author shipped. A picture outside the app's own storage is not readable from
the sandboxed lock-screen extension, which keeps the authored texture there. A
picture chosen for a solid placeholder layer, the user's own or one a preset ships,
is shown as it is: the layer's colour, often the scheme colour, only paints the
placeholder while no picture fills it.

### User shortcuts

Scene wallpapers can declare `usershortcut` properties and invoke them from SceneScript
with `engine.openUserShortcut("<property>")`. In the inspector (`UserShortcutRowView`),
each `usershortcut` row lets the user pick:

- **No action** (`""`)
- **Play / Pause** (`media:playpause`), **Next Track** (`media:next`), or **Previous Track**
  (`media:previous`) — dispatched to the active system media player through
  `DesktopMediaSession`.
- **Open Application…** (`app:<bundleID>`) — opens an application picker for `.app`
  bundles, reads its `CFBundleIdentifier` and display name (rendered via `Text(verbatim:)`),
  and activates or launches that app when triggered.
- **Run Shortcut…** (`shortcut:<name>`) — prompts inline for an Apple Shortcut name with
  an explicit **Save** confirmation, and runs it directly via `/usr/bin/shortcuts run <name>`
  using a non-blocking `Process` with a direct `arguments` array (never shell interpolation)
  and a 15-second timeout so a slow Shortcut never blocks media controls or other displays.
  User-approved `app:` and `shortcut:` actions do not require Media Integration to be on;
  only `media:*` transport commands stay gated on Media Integration consent.

Custom `app:` and `shortcut:` targets enforce strict security boundaries
(`App/Services/Automation/UserShortcutStore.swift`, `UserShortcutExecutor.swift`,
`Renderer/Bridge/src/project/manifest.rs`, `Renderer/Engine/src/Scripting/ScriptEngine.cpp`):

- **Never execute author defaults or cross-wallpaper/non-shortcut triggers:** any `app:` or
  `shortcut:` value authored in `project.json` is stripped to empty at manifest parse time
  (and overwritten in the scene engine), SceneScript only allows `engine.openUserShortcut`
  to read properties declared with `type: "usershortcut"`, the bridge resolves the exact
  owning `wallpaper_id` for each `scene_handle` atomically, and `UserShortcutExecutor` fails
  closed unless `UserShortcutStore` holds an explicit applied approval for that exact
  `(wallpaperID, propertyID, target)` tuple. Staged inspector edits commit to
  `UserShortcutStore` only on **Apply changes** (never on close or **Revert**),
  `UserShortcutStore` stays local-only (excluded from backups), and exported/imported
  property presets strip custom `app:` and `shortcut:` bindings.
- **Argument-safe dispatch:** bundle identifiers accept only bounded ASCII identifier
  characters (`[A-Za-z0-9._-]`, no path traversal); Shortcut names reject Unicode control
  characters, line/paragraph separators, and leading hyphens (`-`) so
  `/usr/bin/shortcuts run <name>` cannot treat a name as an option flag.
- **Anti-spam rate limiting:** `UserShortcutExecutor` enforces a 1.5-second minimum
  cooldown per `(wallpaperID, propertyID)` plus a global burst cap of 3 app/Shortcut
  launches per 10-second sliding window (recorded synchronously before launching) so a
  script calling `engine.openUserShortcut` every frame cannot spam-launch apps or Shortcuts.
  Verified in `Tests/Unit/Automation/UserShortcutExecutorTests.swift`,
  `Renderer/Engine/tests/scenescript_media_event_smoke.cpp`,
  `Renderer/Bridge/src/tests/settings_intents.rs`, and
  `Renderer/Bridge/src/project/contract_tests.rs`.

### Wallpaper Engine options

**Wallpaper Engine options**, the inspector's last card, holds the
options Wallpaper Engine adds to every scene and video wallpaper itself
(`wallpaper64.exe` `sub_140104B60`; `artifacts/we-parity/decompiles/H-P0-2.md`,
`H-P0-3.md`), saved per wallpaper under `engine_options` in its configuration file:

| Row | Control | Default | Notes |
|---|---|---|---|
| **Color adjustments** | switch | off | lists the four sliders below |
| **Brightness**, **Contrast**, **Saturation**, **Hue shift** | slider 0–100 | 50 | listed while **Color adjustments** is on; 50 changes nothing |
| **Image filter** | menu | **No filter** | the colour lookup tables in the shared assets' `materials/lut` |
| **Filter strength** | slider 0–100 | 100 | listed while a filter is chosen |
| **Flip horizontally** | switch | off | mirrors the picture and the pointer |
| **Mouse parallax** | switch | on | scenes whose camera follows the cursor only |
| **Playback rate** | slider 10–200 % | 100 | scenes and videos (Wallpaper Engine offers it for both) |

**Mouse parallax** is listed only for a scene whose own file turns the cursor camera
parallax on (`cameraparallax` true and a mouse influence other than 0); the bridge reads
that once per version of the scene file (`EngineFacade::read_scene_traits`,
`engine/scene_traits.rs`) and a scene it cannot read offers no switch. The image filters
are the `.tex` files directly in `materials/lut` (at most 256, sorted without regard to
case, `engine/lut_catalog.rs`), read again only when that folder changes. A filter's
name is its file name in words: a leading `lutx<digits>_` is dropped, underscores become
spaces and the first letter is capitalised (`lutx32_daisy` reads **Daisy**); it is never
translated. A saved filter that is no longer installed shows no selection, and the
scene draws no filter for it.

The rows work like property rows (`PropertyRowView` with the `.engineOption` scope):
a reset icon, the **Not applied** or **Modified** flag, and values staged until **Apply
changes** keeps them or **Revert** undoes them. The card has its own **Restore all defaults** link, which
stages every option's default, a value behind an off switch included, and touches
neither the authored properties, display settings, audio nor presets; **Revert** undoes
it. The section opens by itself when an option differs from its default or waits for
**Apply changes**, an option restored to its default included. The bridge
refuses an option the wallpaper does not offer, a switch given anything but on or off,
a slider value outside its range, and a filter the assets do not hold
(`edit_engine_option`, `restore_engine_option_default`,
`restore_all_engine_option_defaults`).

A scene shows an edit live under [the Settings switch](#showing-edits-on-the-desktop)
and in the preview window, slider drags included (`pending_engine_options` of
`preview_wallpaper_properties` and `wallpaper_preview`); the renderer changes values,
flip, rate and mouse parallax in place and loads the scene again only when the colour
pass or the filter is switched on or off, or another filter is chosen
([scene rendering](scene-rendering.md#wallpaper-engines-per-wallpaper-options)). A
video's options are saved now and wait for **Apply changes**. Presets hold only the
authored properties.

### Showing edits on the desktop

**Settings → Desktop & Lock Screen → Desktop → Show property edits on the desktop as I
make them** (also available as a quick **Show edits on desktop** toggle in the
inspector's **Wallpaper properties** card for supported scenes, which notes that
it is a global desktop setting applying to the active scene wallpaper on screen)
lets the displays that draw a scene wallpaper follow its pending
properties before **Apply changes**. It is off until the user turns it on, a choice
kept on this Mac only (`WallpaperMachine.livePropertyEdits`, `LivePropertyEditing`)
and left out of backups: the update runs inside the scene that is already playing
instead of loading it again ([live property
edits](scene-rendering.md#live-property-edits)), and the few things a scene reads
only while it loads can differ from a fresh load. The default is
`LivePropertyEditing.buildDefault`.

With the switch on, a slider, a colour, a switch, a choice, **Restore default**,
**Restore all defaults**, a preset's edits, text (on Return or leaving the field) and
a chosen file are each followed by one update once the edits pause for 150 ms
(`PropertyPreviewScheduler`), so a drag or a preset costs a display one update, and an
edit that arrives while one is under way queues one more. The update is the
bridge's `preview_wallpaper_properties(wallpaper_id, show, pending, pending_engine_options)`:
it shows the whole pending state, the [Wallpaper Engine options](#wallpaper-engine-options)
included, on every scene that draws the wallpaper, mirrors included, so a restored
default is back at the authored value. Turning the switch on shows nothing by itself; the
next edit does.

A dragged slider or colour is followed as it goes, with no wait: each step the panel
sends (at most every 100 ms, one at a time, as above) is handed to the bridge in the same
call's `pending` list, which puts it on top of the draft for that call alone. The bridge
checks it like an edit's value (the same kind, range and options, the same refusal) and
keeps it nowhere, so the draft, the dirty state and the saved options never see it.
`BridgeStore` keeps the newest step of each property in `WallpaperEditorState`
(`propertyPreviewValues`, which is not a draft and never counts as a pending edit) so
that every update of the displays and of the preview window in the meantime carries it,
and the update an earlier edit started does not take the drag back a step. It lasts until
the edit that ends the drag (taken or refused), a restore of that property or of every
default, **Revert**, **Apply** or the inspector showing another wallpaper. A step that
arrives while the wallpaper is being applied or reverted is dropped. Releasing the control
saves the value as it always did; when it is the value of the last step, the one update that
follows finds the scenes already showing it and sends them nothing, and otherwise it shows
the saved value.

- A picture (a texture property), a file or a folder, and what a scene reads only
  while it loads (an effect that a switch or choice builds or leaves out, the
  material slot a picture picks) wait for **Apply changes**; the Settings note says
  so. An edit that reveals a layer the scene left out of its render graph makes the
  scene build the graph again once, as a script revealing the layer does, so that edit
  can hitch briefly.
- Nothing is saved. The edit stays pending and **Not applied**, and the lock screen and the
  screen saver keep the saved look ([lock screen](lock-screen.md#use-wallpaper-as-screen-saver)).
  So does the Mission Control picture: it is not taken from a display while it shows an
  edit, whatever asks for it, and it is taken again when Revert, turning the switch off or
  **Apply changes** ends the edit ([when a poster is taken](desktop-picture.md#when-a-poster-is-taken)).
- **Revert** puts the saved look back on the displays and then discards the edit; a
  display that refuses leaves the edit, and Revert can be pressed again. **Apply
  changes** is unchanged: it loads the wallpaper from the saved options, so the scene
  still reloads once.
- Anything else that loads the scene again (a display change, waking, Reapply,
  switching the wallpaper, clearing the shader cache, the repair of a display that
  stopped drawing) shows the saved look. The edit stays pending, and the next edit shows
  it again, even one that leaves the shown document as it was, such as picking a picture.
- Turning the switch off puts the saved look back on every wallpaper whose displays
  were shown an edit; the edits stay pending in the inspector. A refusal is retried the
  next time the switch is turned off.
- Only scene wallpapers are shown. A video has no properties and its Wallpaper Engine
  options wait for **Apply changes**, and a Web wallpaper receives its changed properties
  after **Apply changes**.
- A refused update is logged (`properties: …`) and never shown as an alert, so an edit in
  progress is not interrupted; the next edit tries again. Apply and Revert drop the
  update that is waiting, and the edits Apply itself sends for text it was holding start
  none.

`BridgeStore.showsPropertyEditsOnDesktop` reads the choice for every edit, and
`BridgeStore.stopShowingPropertyEditsOnDesktopAsync` is what turning it off runs.

### Property presets

**Wallpaper properties → Save current…** stores a named preset of the currently
applied authored properties; when pending edits exist, **Apply & Save…** applies
those edits first and then saves the clean applied state as a new preset.
Choose a preset in the picker (picking alone does not apply it) and **Apply**,
**Update preset** (overwrites the selected preset when edits are clean while
keeping its name, id and order), rename or delete it, or export/import its
versioned JSON document. Import saves a new preset and never applies it automatically; a pick that
is not a regular file (an alias, a folder) or is larger than 48 MB is refused with a
message saying what a preset file has to be. These
are wallpaper-specific property presets, not the Performance quality tiers.

Application validates every saved property against current types, limits and
choices before staging edits. Default markers follow the author's current default.
File and directory edits join the same draft transaction, and a failed application
restores draft and selection-permission state. Managed attachments are retained
independently of the current property under `UserAssets/PresetAssets`; deleting a
saved preset does not delete a directory still used by an applied wallpaper, and
ordinary cache cleaning leaves these retained originals alone.

Presets can switch a mode and set fields that mode enables. All values and
resources are validated first; enabled mode controls are edited before dependent
fields, and the bridge reevaluates authored conditions after each draft edit. If a
target field remains disabled, the draft is reverted without applying it.

A preset holds the properties the panel listed when it was saved; one a rule hid
then is left out, and applying the preset leaves it as it is. A preset may still
name a property that a rule hides when it is applied, because the wallpaper's
settings changed since or the preset came from an import: the property is set once
the preset's own edits to the properties that control it show it. A property the
wallpaper no longer defines, or whose type changed, is reported as unknown and
nothing is applied.

Portable documents embed up to 32 MB of managed attachments, within a 48 MB
document limit. Hidden files in retained directories (such as Finder metadata) are
excluded from portable exports. Preset names accept 1–120 characters. Arbitrary
external paths do not grant access on import: select external originals through
the property editor. Missing resources, incompatible author changes, malformed
documents and filesystem-aliasing filenames are errors, not partially applied
presets.

### Image placement

App-generated imported pictures and saved pixiv pages show **Position on screen**.
Drag the preview (with subtle 50% horizontal and vertical center snap guides
while dragging), double-click to recenter to `(50%, 50%)`, pinch with two fingers
or hold `⌥` while scrolling to zoom (bare scroll wheel always scrolls the
inspector), or use its keyboard/position controls and 100–300% zoom; each
target display keeps its own placement. **Reset to Image fit** restores the
Fit/Fill/top-aligned behavior. Original image bytes are unchanged, and changes
reach the running page through properties without resetting its document. An
app-generated page from an earlier template is upgraded once, and only if its
provenance, resources and exact unmodified template match; authored or modified
HTML is never rewritten.

### Fit with blurred backdrop

A display's **Scaling mode** in the inspector, and **Scaling** in **Settings › Displays**
(where it reads **Match with blurred backdrop**), offers **Fit with blurred backdrop** and
**Fill with blurred backdrop** for scene and video wallpapers.

- **Fit with blurred backdrop** shows the whole wallpaper as Fit does, and where the
  display's shape differs from the wallpaper's (a 16:9 scene on a 3440 x 1440 ultrawide or
  a 2056 x 1329 MacBook panel), or when scaled down, it fills the room around it with a
  blurred, darker copy of the same moving picture instead of black.
- **Fill with blurred backdrop** lays the picture out as Fill does: at 100% (Scale factor
  1) or above it covers the display with no extra blur pass, and when scaled down below
  100% it fills the room around the shrunk picture with the same blurred, darker copy of
  the live picture instead of black.

In both modes the picture itself is Fit's or Fill's, pixel for pixel; the copy covers the
screen the way Fill at Scale factor 1 would, centred. Fill, Wallpaper Engine's **Cover**,
stays the default; Wallpaper Engine itself has no blurred fill.

Like every scaling mode each choice is saved at once, for that wallpaper on that display,
and the running wallpaper changes without restarting. The scale factor and the position
sliders move and size the picture as under Fit or Fill; the copy behind it stays centred.
Nothing is blurred, and nothing extra is drawn, when the picture already covers the
display. The lock screen, the screen saver and the Mission Control picture show the same
copy for scenes. A plain video played by the native video player keeps Fit's or Fill's
black bars (the player has no blurred fill, and a note under the menu says so). A web page
always fills its window, so the menu offers the blurred modes only for scenes and videos
(a display already set to one keeps it listed). When a composition leaves room to fill,
the copy costs GPU time on every frame drawn
([scene rendering](scene-rendering.md#fit-with-blurred-backdrop)). An older build reads
either saved choice as Fill.

### Display position

A scene or video wallpaper's card for each display, in the inspector's **Displays**
section, has **Horizontal position** and **Vertical position** sliders (0 to 100%, 50% is
the middle) and a **Center** link, below the frame rate. They decide where the wallpaper
sits when the display leaves room around it (Fit, Fit with blurred backdrop, Original
size, or a Scale factor below 1, which is a Scale percentage below 100%, including under
Fill with blurred backdrop) and which part stays in view when it is larger than the
display (Fill, Fill with blurred backdrop at or above 100%, or a factor above 1). Nothing moves when it already fits the display exactly, and an axis
with no room to spare does not move; the note under the sliders says so. The block is
not offered for a web wallpaper (an image page keeps **Position on screen**, above),
and a mirror display has no card, because it is always centred.

Like the scaling mode, and unlike the Scale factor beside it, a position is not a
draft. A slider sends its value when it is released, or at each keyboard step, and
only the axis that moved, so a horizontal drag never disturbs the vertical position.
The running wallpaper follows without restarting, and the position is saved at once
for that wallpaper on that display. **Apply changes** does not wait for it and
**Revert** does not undo it.

While a slider is being dragged with the pointer the wallpaper also follows the thumb,
showing the newest value about every 100 ms and one step at a time. Those steps are
only shown: nothing is saved, the lock screen, the screen saver and the Mission Control
picture hear nothing, the panel does not redraw, and the saved position is what the
display's options keep reporting. The release is the ordinary move above and is sent
after the step still on its way has been answered, so the last step cannot land after
it. A drag that ends where it began still puts the wallpaper back at the saved
position, and so does a cancelled pointer or a window that loses focus mid-drag. A
refused step is ignored and the release reports its own error. If the panel closes
mid-drag the wallpaper may stay at the last step shown until the next move or until
the scene is rebuilt, which returns it to the saved position; nothing was saved. Key
presses and VoiceOver adjustments have no drag to follow and are saved at once. **Center** puts both axes at 50% and is disabled while
they already are. A request outside 0 to 100% or not a number is refused instead of
being moved to the nearest edge. The command waits its turn behind the user's other
commands, such as a wallpaper switch still running. After a move the Mission Control
picture is taken again ([desktop picture](desktop-picture.md#when-a-poster-is-taken)),
and the lock screen and screen saver draw the wallpaper at the same position
([lock screen](lock-screen.md#where-the-picture-sits)).

A scene honours the position, and so does video playback: the native video players place
their layer by the same layout (`NativeVideoLayout`), so a clip that is larger than the
display, or smaller, sits where the sliders put it whichever player draws it. A mirror is centred,
as it is for a scene. The native player has no per-step preview: while a slider is
dragged the picture on a clip it draws stays where it was, and it moves once the
drag settles on a value, which is what is saved. The Mission Control picture is
taken again after the move.

### Compatibility check

An installed wallpaper's **Compatibility check** reads entry/shared resources and,
for video, asynchronously checks native admission for the selected display: whether
macOS can open the file, since a clip plays at its own frame rate. Checks are explicit
and version/configuration-bound. A scene's entry is the scene package or the scene file
the renderer resolves from the manifest's `file` (`scene.pkg` or `scene.json` for
`scene.json`, `main.pkg` or `main.json` for `main` or `main.exe`), whether or not that is
the file the manifest names. A scene that holds neither reads as missing its entry, even
when the file its manifest names is there, as with an item that ships only a Windows
program, and the renderer is not asked to read it. The project's own `project.json` is
never that scene file, so `project.exe` resolves to `project.pkg` alone.

For a scene, **Check compatibility** also reads the whole scene through the renderer, the
way loading it does (its saved options, the shared resources, the parser and the Metal
translation of its shaders) but without a display, a GPU or sound, so nothing on screen
changes. It takes seconds for a large scene and runs only when the button is pressed,
and only when the shared resources are installed. It answers two rows:

- **Scene shader and graph support** says whether Native Metal would refuse the scene,
  with the renderer's reason, or that it found nothing it cannot draw. Shader compilation
  for the GPU and the render graph only happen when the scene is drawn, so a clean read is
  not a promise.
- **Files the scene names** lists, by layer, the files the scene asks for and does not
  have (at most 64 are recorded and the row shows eight). Wallpaper Engine draws what it
  can, and so does the app: a layer that needs a missing file is drawn without it or not at
  all, and the scene is still applied.

What Native Metal concluded about a scene, from such a check or from running it, is kept in
`SceneDrawVerdicts.json` in the app's support folder for the app build and the scene's files
it was reached with (`project.json` and `scene.pkg` or `scene.json`, by size and date). The
scene row shows it before any check: drawn, nothing found by a check, or refused with the
reason. A new app version, a Workshop update or a reinstall makes it unknown again; a
failure a retry can clear (a frame, the surface) is never kept. Unknown Web runtime
behavior remains **unknown**; readable files and video metadata are not proof of a
displayed frame. The same card says what draws the wallpaper on the display once the runtime
reports it, in words (Native Metal, the native video player, or only that it plays there for
a renderer this version has no words for), with a selectable `Renderer:` line beneath that
keeps the renderer's own id as a problem report quotes it. A report that carries a problem
(today only a video whose file cannot be found, which nothing plays) leads with it instead:
not playing on this display, and the reason. Until the runtime reports, and while the engine
names no renderer, a scene's or a video's card says only that this is shown once the
wallpaper plays on the display; a web page's card has no such line, since nothing reports how
a web page is drawn. For a scene Native Metal cannot draw, it says why it is held.
When the installed project or its entry file is unavailable and the wallpaper is
a Workshop item, the card also offers [Reinstall from Workshop…](workshop-downloads.md#reinstall-from-workshop).

#### Post-download and post-import compatibility cache

Because Steam Workshop public metadata does not declare video codecs or internal scene
dependencies, the app never guesses compatibility before downloading. Once a Workshop
download or local import lands in the library, a low-priority background check runs
asynchronously and caches the summarized verdict in `Cache/CompatibilityCache.json`
(excluded from backups).

- Each cached entry is keyed by wallpaper ID and automatically invalidated whenever the app
  version/build, shared scene assets folder/markers, project directory fingerprint, or
  video entry file stamp changes.
- Before you run a display-specific **Check compatibility**, the **Compatibility check**
  card displays the cached pre-check badge purely from in-memory state (never reading disk
  from SwiftUI view bodies).

### Per-wallpaper quality

For supported scene and web wallpapers, the **Quality** card in the Inspector lets you
override global [Performance](performance.md#per-wallpaper-quality-overrides) settings for
just that wallpaper:

- **Internal render scale** (scenes and web wallpapers): defaults to **Use global setting**
  and takes effect live without reparsing the project.
- **Override scene quality** (scenes only): enables per-wallpaper **Antialiasing (MSAA)**,
  **Shadows**, **Volumetrics**, **Reflections** and **Post-processing**, reloading only the
  displays showing that wallpaper when changed.
- **Reset to global settings** clears both overrides back to the global defaults.
- When a wallpaper has a **High** energy rating, the Inspector header also surfaces a
  one-click **Lower quality** action. Battery and thermal throttling always apply via
  `.min(...)` on top of any per-wallpaper override.

### Black bars

An installed video's **Black bars** card looks for bars baked into the picture
itself, such as a 2.39:1 film inside a 16:9 file or a 4:3 clip inside 16:9.
**Look for black bars** is an explicit click: it decodes five frames at 10, 30, 50,
70 and 90% of the clip (frames that land on the same moment count once), measures
the bars in each and reports what most of them agree on. The check is read-only:
nothing is applied, rewritten or saved. Results are held in memory for the last
16 wallpapers checked and read as not checked again after a library refresh or a
restart; selecting another wallpaper cancels a check that is still running.
Acting on a result is a separate click, described under
[Set scale factor](#set-scale-factor).

- **No black bars found**, or **Black bars found** with their size as a share of the
  picture on each side. Bars on both ends of one axis, or all four sides, are
  reported only when they are about the same size.
- With the target display in **Fill**, the card names the scale factor that crops
  the bars off that display. The factor depends on the display's proportions under
  the engine's Fill layout (a 21:9 display already crops the top and bottom of a
  16:9 video, so the card may say Fill already does it), is rounded up to two
  decimals and carries half a percent of overscan. In any other scaling mode the
  bars are reported and no factor is named.
- **Uneven** bars (one side only, or lopsided) get no factor, because a centred
  zoom would also cut picture. Bars that add up to more than 45% of an axis are
  treated as unreliable and nothing is suggested.
- The card says it cannot tell when the sampled frames are too dark, disagree about
  where the bars are, or are too few after repeats are dropped. It says it cannot
  check when AVFoundation cannot read the file (WebM, Matroska and AVI are not
  readable there), the file has no video track, reading takes longer than 20
  seconds, or the file changed while it was being read.

#### Set scale factor

When a factor is named, **Set scale factor to ×N** fills in the target display's
**Scale factor** with it. The click goes through the same bridge call as the
Displays section's field, so it joins the pending changes: **Apply changes** saves
it and **Revert** restores the saved factor, and like typing in that field it is
previewed on the display while the wallpaper is playing there. The button names only
the wallpaper and display; the factor is recomputed from the stored bars, the clip's
proportions and the display's size at the moment of the click, so nothing the view
holds can change it.

The click is refused, and changes nothing, when the card no longer matches what is
selected and configured: another wallpaper or display, a mirror or disabled
display, a mode other than Fill, a result from before a library refresh, or a
display that already has the factor or a larger one (the user's own larger factor
is never lowered). Before it acts, the app re-reads the video file's size, date
and identity; if the file was replaced since the check, the result is dropped, the
click reports that the video changed, and the card goes back to offering a new
look.

Both video players apply the scale factor with the same Fill layout ([Video
playback](performance.md#video-playback)), so the button does not depend on which one
plays the clip. Once the display holds the factor the card drops the button. It adds
the line about Apply changes and Revert only for the factor this card set, and only
while that factor is still waiting in the unsaved draft: the app remembers what it
set, and forgets it when the draft is applied or reverted, the factor is edited, or
another wallpaper or display is shown. A factor that was already saved never gets the
line, however many other edits the wallpaper has pending. The numbers on the card come
from the stores, not from what the view did last. The lock-screen configuration
carries the display's scale factor as well; no routine test exercises that path.

Sampled evidence is not proof: a scene that keeps a black border through all five
samples looks like bars, burnt-in subtitles shorten a bar in the frames that carry
them, and the thresholds are this app's own, exercised on generated H.264 clips
and not on a corpus of real wallpapers. Anamorphic (non-square pixel) clips can be
a percent or two off, which the overscan covers. Mirror displays hold their own
scale factor and are not covered.

### Video loop trim

An installed video wallpaper's **Loop trim** card (`VideoTrimCard`) lets you loop a
selected sub-range of the clip without re-encoding or using extra GPU memory:

- **Start** and **End** sliders with `MM:SS.t` readouts enforce a minimum loop duration
  of `0.5` seconds; **Reset to full clip** removes the saved trim and loops the whole
  video again.
- **AVFoundation playback (`NativeVideoPlayer`)** applies the clamped `CMTimeRange`
  directly to `AVPlayerLooper(player:templateItem:timeRange:)`, rebuilding the looper
  live when adjusted without spending the pipeline recovery budget.
- **WebM / Matroska playback (`WebMPlayer` / `WebMFeeder`)** seeks to the nearest
  keyframe at or before the trim start, marks preroll frames before `start` with
  `DoNotDisplay`, drops frames beyond `end`, and wraps seamlessly back to `start` on
  each pass.
- Ranges are persisted per wallpaper under the allowlisted `WallpaperMachine.videoTrimRanges`
  preference (`VideoTrimStore`), clamped cleanly against the actual asset duration at
  playback time, included in backups, and removed when the wallpaper is moved to Trash.
