# Linked folders

Settings → **Library & Steam** → **Linked folders** links folders of your own wallpapers
(on the Desktop, in Documents, on another drive) to the library once. A file you add to a
linked folder is imported; a file you delete from it can leave the library too. Each folder
has its own **Mirror deletions** switch, off by default.

The library keeps copying what it imports, as every import does: the folder is never
written to, and playback never reads from it.

## What a link records

`LinkedFolders.json` in the app-support folder (`ClientPaths.linkedFoldersURL`, so
`WALLPAPER_MACHINE_HOME` moves it too) keeps, for each link (`LinkedFolder`): the folder's
path, a plain bookmark to find it after a rename, the identity of the selected directory,
and **Mirror deletions**. Each file's record keeps its identity, size, modification time,
the library id it became, and whether this link imported the item. While identifiable placeholder
objects are present, the link also keeps their versions and any source identities they could
still represent. It never reads a placeholder’s contents. The record is local
to this Mac: backups and sync folders leave it out. It is written off the main thread, one
save after another. A file that is there but cannot be read is never saved over: links cannot
be changed until it can. One that reads but does not decode is renamed to
`LinkedFolders.unreadable.json` and the app starts without links. A link the user adds,
unlinks or switches is kept only once it is saved.

Linking a folder inside the library or WallpaperMachine's own folders, or one that holds
them, is refused, and so is linking a folder twice. macOS may ask once for access to the
Desktop or Documents folder the first time a linked folder there is read.

A linked source needs a persistent volume UUID and persistent object IDs. The app checks the
volume's advertised capability rather than assuming a drive's format. On supporting volumes
(including APFS and Mac OS Extended), Darwin's `getattrlist(2)` documents
`ATTR_CMNEXT_LINKID` as persistent across remounts. The link records this ID with the volume
UUID and creation time, for both the directory and each source. Neither the inode from
`fileIdentifierKey` nor the restart-scoped `fileResourceIdentifierKey` is a substitute.
A volume that cannot supply the required identity cannot be linked; manual import still works.

Older records saved only a path, sometimes a bookmark, and per-file inodes. They contain no
verified identity for the root. These links wait without importing, replacing or removing
anything, even if the bookmark resolves to a readable directory. To follow the folder again,
unlink it and select it again. Its existing wallpapers and their metadata stay in the library;
the new link treats them as already installed, not as copies it owns.

## When the folder is looked at

`LinkedFolderCoordinator` belongs to the app, so folders are followed whether or not the
panel is open:

- once the library has been read at launch, and again after the Mac wakes, when any disk
  mounts, and when the library's own drive comes back (`StorageVolumeMonitor`), because
  FSEvents cannot report what changed while the app was not running;
- whenever the folder changes, through one `DirectoryWatcher` per link (FSEvents, debounced,
  no polling). If the folder or a parent is renamed or moved on the same volume, the watcher
  signals another look. When the bookmark finds the same folder, the watch moves to its new path.
  If names change during a scan of the same readable folder, that scan is discarded and
  retried after a short delay. If the scanned path disappears, the app checks the bookmark
  once more before dropping the watch. A retry follows a moved folder only if its identity
  still matches; a missing or unreadable folder is not polled.
  While the folder is missing, its nearest existing parent is watched instead, so
  a folder put back is noticed; not the home folder, `/` or `/Volumes`, whose changes never
  stop: a folder directly under them waits for a wake, a disk mounting or the panel opening;
- a few seconds after a look that found a file new or still changing, once, so a file whose
  copy has finished is imported. Nothing runs while no file is waiting.

A look reads the folder's top level only (`LinkedFolderScanner`): every file the import takes
(videos, pictures, HTML) and every Wallpaper Engine project folder (one holding a
`project.json`). A project's stamp is its total size, its newest date and a digest of each
file's relative path, size, date and file id, so two files swapping names count as a change.
When a preset names a base project beside it, both directories must settle before import.
Changing only that sibling also updates the preset. An unreadable or evicted sibling project
makes the preset wait. If the name is absent or belongs to a local non-directory (including
a symbolic link, which is not followed), the preset uses the installed base instead. The
installed base is copied at import time: changing it alone does not update the linked preset.
A project copied from the Workshop under another name gets the id its manifest names, as the
import gives it. Hidden files, links and other files are skipped; subfolders that are not
projects are not entered. Every name the folder lists counts as present, even when it cannot
be read (a project folder without permission, a file iCloud Drive evicted to a `.name.icloud`
placeholder): a recorded file is taken for deleted only when its name is gone.

## What a look changes

`LinkedFolderPlanner` decides, from the folder and the record alone:

- **A new or changed file** is imported once two looks in a row see the same identity, size
  and modification time. An atomic save counts as a change even if the replacement has
  exactly the previous size and modification time. The import
  goes through `LibraryImportStore` with **Replace if changed**, shows as any import does in
  the toolbar, and its ids follow the import's rules (`local-<name>`, `image-<name>`, a
  project's folder name or recognized Workshop id). A file whose import failed is retried
  when it changes, on the next launch, or after the library drive reconnects. Ordinary watcher
  events do not repeatedly import an unchanged invalid file. While another import runs, the
  link waits for it. If the library itself cannot be written, the error appears in Settings;
  the link does not poll a failing disk.
- **A renamed file** (the same file id under another name) keeps its wallpaper, favorites and
  playlist entries. A file renamed and changed is imported under its new name's id; with
  Mirror deletions on, the item under the old name is removed in the same look. A rename onto
  an id another wallpaper already has is not imported.
- **A deleted file**, with Mirror deletions on, leaves the library through the same removal
  as the panel's Delete (`removeLinkedFolderWallpapers`: moved to the Trash, other wallpapers
  take its place on displays, and its favorites, playlist entries, collections, presets and the
  rest are forgotten). With it off, the wallpaper stays and the folder's row counts it as kept
  after leaving the folder. Turning the switch on later does not remove those.
- **Only what the link imported** is ever replaced or removed. The link records the identity
  of the managed directory when it publishes a copy. A new import cannot overwrite an existing
  destination, even one the library scan did not recognize. Before replacing or trashing a
  copy, the app checks its identity again. If you delete a wallpaper and hand-import a new
  one under the same name, that new copy, its favorites and its playlists are left alone.
  If you delete only the library copy, it stays deleted until the source changes; the next
  edit imports it again without overwriting anything that appeared in the meantime.
  Moving the library through Settings keeps the link to directories the move copied and
  verified. A hand-installed replacement does not acquire ownership just because it moved
  with the library.
  An already installed Workshop item, hand import or another link's copy is left alone. Ids are
  reserved without case: a file renamed only in case updates its existing library directory
  under the original spelling, even if a separate directory matches the new spelling on a
  case-sensitive disk. A file with no owned directory cannot claim another wallpaper just
  because their ids differ only in case.

Files are followed by identity before their name: two files that swap names keep their own
wallpapers. A renamed project whose identity can be read keeps its wallpaper even while its
contents are unreadable. A hidden or unsupported backup does not claim the wallpaper: a
replacement at the original name updates it after two stable looks. If no replacement
arrives, renaming the source to a backup does not trash the wallpaper; deleting the backup
later counts as a departure under the current Mirror deletions setting. If one file takes the
name of another that was deleted, the surviving file keeps its own wallpaper and metadata.
The displaced wallpaper stays in the library but is no longer owned by the link. Renamed and
changed files that replace many of a link's wallpapers at once are held for **Move to Trash**
or **Keep** like departed files, and a file back under a name whose
wallpaper was about to be replaced keeps that wallpaper and is imported over it once settled.
A removal waits whenever the watcher reported a change to the folder since the look that
decided it, or another look is queued; the next look decides again. Just before each move to
Trash, the app also checks the source folder itself: it must still be readable and unchanged
since the scan, and a departed file and its iCloud placeholder must both still be absent.
This protects a file put back before the watcher delivers its event. A renamed and edited
file can still replace its old wallpaper: the new name is expected to be present. The link
also remembers the source name under which it imported the old copy. If a project returns
there with an incomplete manifest or an evicted asset, the old copy is kept until the link
can identify the project. On a case-insensitive source volume, a change in spelling alone
does not strand the old copy: the old path must resolve to the same object the scan
identified under the new name and library id. For older records without that name, an
unidentifiable project defers queued replacement removals. On a case-sensitive library
volume a wallpaper whose id differs only in case is never reclaimed,
replaced or removed by a link. A record that could not be read is read again at the next edit.

If an import finishes but its ownership record cannot be saved, Settings shows the error.
The next scan retries the save without importing the file again. Quitting waits for outstanding
writes and retries a failed save before reporting whether the records made it to disk.

The removal clears data the panel owns, so it runs while the control panel is open; removals
found while it is closed wait in the record and run when it opens. A file whose wallpaper is
due to be removed stays in the record (`leaving`) until it is: if it comes back first, under
its name or renamed, the removal is called off and a changed file is imported. Just before
anything moves, in its turn in the command queue, the removal asks the link again what is
still due, so an unlink or Mirror deletions turned off meanwhile removes nothing; turning it off
keeps every wallpaper still due. A batch cut at the panel's limit (4,096) goes on at once.

Once a copy moves to Trash, a failed metadata write never sends it through Trash again.
The panel remembers which cleanup is outstanding in local preferences, independently of
whether the folder stays linked. Opening the panel, a folder change, a wake or a disk mount
gives that cleanup another turn; it does not poll. If a new item occupies the managed path
before the retry, the pending cleanup is dropped without touching the new item's metadata.

## Safety

- A folder that is missing, unreadable, in the Trash, or on a disk that is not connected
  changes nothing. A failed bookmark is never retried by path. Even a successful resolution
  must lead to the saved directory identity. Another disk mounted at the same path, or
  another folder with the same name on the same disk, cannot authorize an import or a removal.
  Imports verify the root and source identities before reading. Before reporting an identical
  copy or publishing a staged one, they verify those identities and compare the current
  source stamp with the settled scan, including each file's metadata in a project folder
  and the identity and contents stamp of any sibling base copied for a preset.
  A mismatch discards the result and triggers another scan. This is not an atomic filesystem
  snapshot: an edit after the check, or one that preserves identity, size and recorded
  modification time, can go undetected.
- A name the folder still lists is never taken for deleted, whether or not it can be read.
  If iCloud has evicted a file inside a project, the installed copy is kept until the
  complete source is available again. When a name or placeholder cannot be identified,
  departures wait: it may be a renamed source. A placeholder already observed alongside a
  source does not block that source’s next atomic save while the placeholder stays unchanged.
  If the replacement and the eviction first appear together, even a familiar placeholder name
  could be the original file renamed: the update waits. The Trash on an external volume is
  also ignored.
- More than 20 removals at once, or more than a quarter of the link's wallpapers (a single
  file is never held), are not applied: the folder's row asks **Move to Trash** (confirmed
  again) or **Keep**, which keeps them and does not ask about them again. Removals decided one
  at a time while the panel was closed are counted together, including old copies left by
  renames with edits. A replacement blocked by an unreadable source is not counted. If it
  was already held, it still needs confirmation when it becomes eligible again.
  Confirming removes only the wallpapers the confirmation counted;
  any that left while it was open are asked about next.
- Nothing is imported or removed while the library's drive is away.
- **Unlink** stops following the folder; what it imported stays in the library.

## Tests

`LinkedFolderPlannerTests` (new and changed files only once their size holds still, renames
by file id, deletions with Mirror deletions on and off, only the link's own items, ids that
differ only in case, an import that landed on an installed wallpaper, a rename onto another
wallpaper's id, an unavailable folder, unreadable and evicted names, the mass-removal guard
with confirm, keep and removals queued while no panel was open, files back before their
removal, failed imports, reading the import report) and `LinkedFolderCoordinatorTests` (two
looks before an import, removals waiting for an open panel, an unreadable folder, unlinking
or turning Mirror deletions off during an import, a rename and edit handled in one look,
confirming only what was counted, a missing folder watched through its parent, a file another
import added during the scan, a link that could not be saved, a record that could not be read,
refused folders), over fake folders, imports and removals and a temporary record file;
`LinkedFolderScannerTests` (a Workshop copy's manifest id, swapped file names, an unreadable
project) on a temporary folder.
