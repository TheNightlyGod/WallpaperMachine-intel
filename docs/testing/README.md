# Testing

## Verification tiers

| Scope | Commands |
|---|---|
| Scripts, catalogs, lints, docs | `python3 scripts/test.py --python-only` |
| Targeted Swift iteration | `python3 scripts/test.py --only <TestClass>` |
| Routine local gate | `python3 scripts/test.py` |
| Rust crates (`Renderer/{Shader,Core,Bridge}`) | `python3 scripts/check_rust.py` |
| C++ renderer / engine | `python3 scripts/check_renderer.py` |
| Desktop UI (explicitly authorized only) | `python3 scripts/test.py --ui` |

All test logs and `.xcresult` bundles land in Git-ignored `artifacts/tests/`. Report skipped
asset/network checks explicitly; a missing verdict is a blocked gate, not a pass.
