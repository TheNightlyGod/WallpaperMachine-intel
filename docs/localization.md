# Localization

Shipped languages are registered in `App/Services/Localization/AppLanguage.swift` and verified
against `App/Resources/Localizable.xcstrings` and `Extension/Localizable.xcstrings` by
`scripts/tests/test_localization_catalogs.py` and `scripts/tests/test_panel_localization.py`.

## The panel's live language

- AppKit menus/alerts use `String(localized:)` (launch language).
- Control panel views follow the live language switch: SwiftUI literals (`Text("…")`, `Button("…")`,
  etc.) localize directly; `String`-taking APIs (`.help`, `.navigationTitle`, accessibility labels,
  model strings) use `L("…")`; runtime keys use `PanelLocale.shared.catalogString(_:)`.
- New user-facing strings must be added in every shipped language in the same change.

## Contributing translations

Translations are managed on [Crowdin](https://translate.wallpapermachine.app/project/wallpaper-machine)
and synced daily via `.github/workflows/crowdin.yml` (`scripts/crowdin_sync.py`). Direct PR edits
to existing strings are overwritten by approved Crowdin translations unless pushed with
`python3 scripts/crowdin_sync.py push --overwrite`; new strings seed Crowdin automatically.
