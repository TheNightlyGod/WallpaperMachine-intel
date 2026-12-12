# Repository layout

Non-obvious generated, vendored, and disposable paths (explore directories directly for current files):

| Path | Role |
|---|---|
| `project.yml` | Single source of truth for Xcode targets/settings/versions; regenerate `WallpaperMachine.xcodeproj/` with `xcodegen generate`. |
| `App/Bridge/Generated/` | Generated UniFFI Swift bindings (`scripts/build.py`); never hand-edit. |
| `ThirdParty/` | Vendored third-party code only; every directory is tracked in `ThirdParty/provenance.json`. |
| `Packaging/dmg/` | Generated DMG background (`python3 scripts/brand.py --dmg`). |
| `scripts/code_health_baseline.json` | CodeScene health ratchet (`python3 scripts/check_code_health.py --update-baseline`). |
| `artifacts/`, `build/` | Git-ignored disposable test evidence and Xcode build output (`python3 scripts/clean.py`). |
