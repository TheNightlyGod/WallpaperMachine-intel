# Build and packaging

Run `python3 scripts/build.py --help` and `python3 scripts/package.py --help` for current flags.

## Prerequisites

For Nix installation, see [nix.md](nix.md).

- **Hardware / OS:** Apple Silicon (`arm64`), macOS 15.6+ with full Xcode 26 (`xcode-select`) and
  the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`). App deployment target is
  macOS 15.0 (lock-screen extension activates on macOS 26+).
- **Homebrew renderer deps:** `brew install quickjs-ng libpng brotli lz4 nlohmann-json argparse`
- **Build tools:** `brew install rustup python cmake ninja pkg-config xcodegen` (Python 3.11+,
  Rust toolchain pinned by `Renderer/rust-toolchain.toml`).

Quick start:

```sh
python3 scripts/build.py --configuration Release
python3 scripts/package.py --configuration Release --install
```

### Release signing

Published releases are signed with Developer ID (`DT6YQU64FF`), hardened runtime, secure
timestamp, and notarized/stapled on both the `.app` and `.dmg`. The designated requirement pins
team ID `DT6YQU64FF` (not a specific leaf certificate) so macOS preserves Keychain, System Audio,
and Apple Events permissions across updates.
