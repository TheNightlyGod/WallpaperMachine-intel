# Agent rules

- **Safety & permissions:** Never control the desktop, open windows, take screenshots, change
  desktop wallpaper/appearance, touch audio hardware, trigger permission prompts, start a new
  Steam login, or install/restart the app without explicit user authorization.
- **Releases & Git:** Never edit version numbers by hand (`project.yml` is bumped by CI) or add a
  `release:` commit line unless asked to cut a release. Never push, amend, or force-push unless
  asked. Ask before committing unless local rules opt in.
- **General fixes:** Fix the general mechanism (never special-case a wallpaper by Workshop ID,
  title, path, or hash) and avoid adding per-frame, memory, or energy overhead.
- **Verify & clean up:** Run `python3 scripts/test.py` (`--python-only` or `--only <Class>` while
  iterating), `scripts/check_rust.py` for Rust, and `scripts/check_renderer.py` for C++/renderer.
  Build Release (`scripts/build.py --configuration Release`) only when asked. Delete this task's
  ad-hoc files under `artifacts/` before finishing (keep shared `artifacts/we-reference/shots/`).
