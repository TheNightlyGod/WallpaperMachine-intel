# Architecture

WallpaperMachine is a macOS/arm64 application combining an AppKit/SwiftUI host (`App/`), a
sandboxed ExtensionKit lock-screen extension (`Extension/`), shared extension-safe contracts
(`Shared/`), and a Rust/C++ Metal renderer (`Renderer/`).

### Desktop wallpaper windows and private-API handling

`SystemWallpaperStore` serializes macOS wallpaper-store writes and `WallpaperAgent` restarts on a
FIFO queue across suspension points.

Three owners create live desktop windows:
- Scene wallpapers: `MWEWallpaperDesktopWindow` (`Renderer/Core/src/window.rs`) hosting a `CAMetalLayer`.
- Web wallpapers: `MWEWebWallpaperDesktopWindow` (`App/Services/WebWallpaper/`).
- Native video: `MWENativeVideoDesktopWindow` and `MWEWebMVideoDesktopWindow` (`App/Services/NativeVideo/`).

All wallpaper windows set `canHide = false` so hiding the app hides only the control panel. When
per-Space wallpapers are enabled ([Spaces](features/spaces.md#windows-that-stay-on-their-desktop)),
`WallpaperSpacePinning` pins windows to their desktops via optional private CoreGraphics calls,
`WallpaperSpaceParking` keeps unvisited desktops muted/paused with memory-pressure cleanup, and
`WallpaperSpaceReplicas` supplies single-Space still windows sharing one captured image.

Scene replacement is transactional on the `CAMetalLayer` (`begin_layer_swap` / `revert_layer_swap`)
so a failed load restores the previous layer cleanly.
