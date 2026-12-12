#!/usr/bin/env python3
"""Enforce repository layout, Swift layer/test isolation, panel hygiene and script rules without Xcode.

Each check replaces prose rules that previously lived only in AGENTS.md, docs/conventions.md and
docs/repository-layout.md with an automated check that runs on every pull request in Checks
(`python3 scripts/test.py --python-only`). Shrink-only allowlists fail when a listed file is clean
so legacy exceptions cannot linger.
"""
import ast
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_localization_catalogs import ROOT  # noqa: E402
from test_panel_lazy_lists import blank_comments_and_strings  # noqa: E402

SCRIPTS = ROOT / "scripts"
APP = ROOT / "App"
EXTENSION = ROOT / "Extension"
SHARED = ROOT / "Shared"
TESTS_UNIT = ROOT / "Tests" / "Unit"
PANEL = APP / "Views" / "ControlPanel"
DOCS = ROOT / "docs"
THIRD_PARTY = ROOT / "ThirdParty"
RENDERER = ROOT / "Renderer"

GENERATED_BRIDGE = "App/Bridge/Generated/"
DESKTOP_ACTIONS_OWNER = "App/Services/Lifecycle/DesktopActions.swift"
CLIENT_PATHS_OWNERS = (
    "App/Services/Library/ClientPaths.swift",
    "Shared/LockScreenConfiguration.swift",
)
TEMP_DEFAULTS_OWNER = "Tests/Unit/Support/TemporaryDefaults.swift"
PANEL_DIALOGS_OWNER = "App/Views/ControlPanel/Model/PanelDialogs.swift"
PANEL_EMPTY_STATE_OWNER = "App/Views/ControlPanel/Components/PanelEmptyState.swift"

# Shrink-only allowlists for existing exceptions; remove an entry once the file is migrated.
UNIT_TEST_STANDARD_DEFAULTS_ALLOWLIST = {
    "Tests/Unit/Library/ClientPreferencesTests.swift":
        "asserts ClientPreferences.resolve falls back to UserDefaults.standard when env is unset",
}
CONTENT_UNAVAILABLE_ALLOWLIST = {
    "App/Views/ControlPanel/BridgeUnavailableView.swift":
        "top-level window fallback outside detail column",
}
RAW_LINK_ALLOWLIST = {
    "App/Views/ControlPanel/Components/ReleaseNotesEntryView.swift":
        "release notes link not yet migrated to ExternalLink",
}

FORBIDDEN_TRACKED_PREFIXES = (
    "artifacts/",
    "build/",
    ".commandcode/",
    ".conductor/",
    ".omo/",
    ".omp/",
    ".pi/",
    "node_modules/",
)
FORBIDDEN_TRACKED_EXACT = frozenset({
    "CLAUDE.local.md",
    "package.json",
    "package-lock.json",
})
ALLOWED_AGENT_PREFIXES = (
    ".agents/skills/",
    ".claude/skills/",
)

PRINT_CALL = re.compile(r"(?<![\w.])print\s*\(")
HARDCODED_APP_SUPPORT = re.compile(r"Library/Application Support/WallpaperMachine")
IMPORT_SWIFTUI = re.compile(r"^\s*import\s+SwiftUI\b", re.M)
SWIFTUI_VIEW_CONFORMANCE = re.compile(r"\b(?:struct|class|enum)\s+\w+[^{]*:\s*[^{]*\bView\b")
DESKTOP_ACTION_BYPASS = re.compile(
    r"\b(?:NSWorkspace\.shared\.(?:open|activateFileViewerSelecting|selectFile)|NSApp\.hide)\s*\("
)
USER_DEFAULTS_STANDARD = re.compile(r"\bUserDefaults\.standard\b")
USER_DEFAULTS_SUITE = re.compile(r"\bUserDefaults\s*\(\s*suiteName:")
NSAPP_APPEARANCE = re.compile(r"\bNSApp\.appearance\b")
DOCUMENTS_ACCESS = re.compile(r"(?:~/Documents|/Documents/|\.documentDirectory\b)")
NS_ALERT_CALL = re.compile(r"\bNSAlert\s*\(")
NS_FILE_PANEL_CALL = re.compile(r"\bNS(?:Open|Save)Panel\s*\(")
CONTENT_UNAVAILABLE = re.compile(r"\bContentUnavailableView\b")
RAW_SWIFTUI_LINK = re.compile(r"(?<![\w.])Link\s*\(")
CMAKE_ADD_EXECUTABLE = re.compile(r"\badd_executable\(\s*([A-Za-z0-9_]+)")
DOC_FILENAME = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*\.md$")
SCRIPT_FILENAME = re.compile(r"^[a-z][a-z0-9_]*\.py$")
H1_HEADING = re.compile(r"^# \S")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")


def relative(path):
    return path.relative_to(ROOT).as_posix()


def swift_files(roots, *, exclude_prefixes=()):
    for root in roots:
        if not root.exists():
            continue
        for path in sorted(root.rglob("*.swift")):
            rel = relative(path)
            if any(rel.startswith(prefix) for prefix in exclude_prefixes):
                continue
            yield path, rel


def scan_code(text, pattern):
    """Line numbers where `pattern` matches Swift `text` outside comments and string literals."""
    code = blank_comments_and_strings(text)
    return [code.count("\n", 0, match.start()) + 1 for match in pattern.finditer(code)]


def scan_raw_non_comments(text, pattern):
    """Line numbers where `pattern` matches `text` outside `//` and `/* */` comments (strings kept)."""
    lines = []
    in_block = False
    for number, line in enumerate(text.splitlines(), start=1):
        cleaned = line
        if in_block:
            end = cleaned.find("*/")
            if end < 0:
                continue
            cleaned = cleaned[end + 2:]
            in_block = False
        while "/*" in cleaned:
            start = cleaned.index("/*")
            end = cleaned.find("*/", start + 2)
            if end < 0:
                cleaned = cleaned[:start]
                in_block = True
                break
            cleaned = cleaned[:start] + cleaned[end + 2:]
        stripped = cleaned.lstrip()
        if stripped.startswith("//"):
            continue
        if pattern.search(cleaned):
            lines.append(number)
    return lines


def check_allowlisted_scan(files, pattern, allowlist, *, scanner=scan_code):
    """Return `(unexpected_hits, stale_allowlist_entries)`."""
    hits_by_file = {}
    for path, rel in files:
        hits = scanner(path.read_text(encoding="utf-8"), pattern)
        if hits:
            hits_by_file[rel] = hits
    unexpected = [
        f"{rel}:{line}"
        for rel, lines in sorted(hits_by_file.items())
        if rel not in allowlist
        for line in lines
    ]
    stale = sorted(rel for rel in allowlist if rel not in hits_by_file)
    return unexpected, stale


def tracked_files():
    out = subprocess.check_output(["git", "ls-files"], cwd=ROOT, text=True)
    return [line for line in out.splitlines() if line]


def h1_count(text):
    """Count `# ` headings outside fenced code blocks."""
    fence = None
    count = 0
    for line in text.splitlines():
        match = FENCE.match(line)
        if fence is None:
            if match:
                fence = match.group(1)
            elif H1_HEADING.match(line):
                count += 1
        elif match and match.group(1)[0] == fence[0] and len(match.group(1)) >= len(fence):
            fence = None
    return count


def h2_count(text):
    """Count `## ` headings outside fenced code blocks."""
    fence = None
    count = 0
    for line in text.splitlines():
        match = FENCE.match(line)
        if fence is None:
            if match:
                fence = match.group(1)
            elif line.startswith("## "):
                count += 1
        elif match and match.group(1)[0] == fence[0] and len(match.group(1)) >= len(fence):
            fence = None
    return count


def non_stdlib_imports(path, local_modules):
    """Top-level imports in Python file `path` that are neither stdlib nor in `local_modules`."""
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    bad = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                top = alias.name.split(".")[0]
                if top not in sys.stdlib_module_names and top not in local_modules:
                    bad.append(top)
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
            top = node.module.split(".")[0]
            if top not in sys.stdlib_module_names and top not in local_modules:
                bad.append(top)
    return bad


class RepoInvariantTests(unittest.TestCase):
    def test_claude_md_is_a_relative_symlink_to_agents_md(self):
        claude = ROOT / "CLAUDE.md"
        self.assertTrue(claude.is_symlink(), "CLAUDE.md must stay a symlink to AGENTS.md")
        self.assertEqual(os.readlink(claude), "AGENTS.md")
        self.assertTrue((ROOT / "AGENTS.md").is_file(), "AGENTS.md must exist")

    def test_no_disposable_or_machine_local_agent_state_is_tracked(self):
        violations = []
        for rel in tracked_files():
            if rel in FORBIDDEN_TRACKED_EXACT or rel.startswith(FORBIDDEN_TRACKED_PREFIXES):
                violations.append(rel)
            elif rel.startswith((".agents/", ".claude/")) and not rel.startswith(ALLOWED_AGENT_PREFIXES):
                violations.append(rel)
        self.assertEqual(violations, [], "Disposable or machine-local agent files must not be tracked in Git.")

    def test_scripts_are_snake_case_documented_stdlib_python_with_no_shell_wrappers(self):
        shell_files = [
            relative(path)
            for path in sorted(SCRIPTS.rglob("*"))
            if path.is_file() and path.suffix in {".sh", ".bash", ".zsh"}
        ]
        self.assertEqual(shell_files, [], "scripts/ is Python-only; do not add shell wrappers.")

        local_modules = (
            {p.stem for p in SCRIPTS.glob("*.py")}
            | {"lib"}
            | {p.stem for p in (SCRIPTS / "lib").glob("*.py")}
            | {p.stem for p in (SCRIPTS / "tests").glob("*.py")}
        )
        bad_names, missing_docs, third_party = [], [], []
        for path in sorted(SCRIPTS.rglob("*.py")):
            if "__pycache__" in path.parts or "fixtures" in path.parts:
                continue
            rel = relative(path)
            if path.name != "__init__.py":
                if not SCRIPT_FILENAME.match(path.name):
                    bad_names.append(rel)
                tree = ast.parse(path.read_text(encoding="utf-8"), filename=rel)
                if not ast.get_docstring(tree):
                    missing_docs.append(rel)
            for module in non_stdlib_imports(path, local_modules):
                third_party.append(f"{rel}: imports {module}")
        self.assertEqual(bad_names, [], "Python scripts in scripts/ must use snake_case.py.")
        self.assertEqual(missing_docs, [], "Every Python script in scripts/ needs a module docstring.")
        self.assertEqual(third_party, [], "scripts/ must stay Python standard library only.")

    def test_third_party_directories_are_recorded_in_provenance_and_hold_no_swift(self):
        provenance = json.loads((THIRD_PARTY / "provenance.json").read_text(encoding="utf-8"))
        recorded_dirs = {
            entry["directory"]
            for entry in provenance.values()
            if isinstance(entry, dict) and isinstance(entry.get("directory"), str)
        }
        actual_dirs = {
            f"ThirdParty/{entry.name}"
            for entry in THIRD_PARTY.iterdir()
            if entry.is_dir() and entry.name != "received-licenses"
        }
        self.assertEqual(
            sorted(actual_dirs - recorded_dirs), [],
            "Every vendored directory in ThirdParty/ must be recorded in ThirdParty/provenance.json.",
        )
        swift_in_third_party = [relative(p) for p in sorted(THIRD_PARTY.rglob("*.swift"))]
        self.assertEqual(swift_in_third_party, [], "No first-party Swift code belongs under ThirdParty/.")

    def test_every_renderer_cmake_test_binary_is_registered_in_check_renderer(self):
        checker = (SCRIPTS / "check_renderer.py").read_text(encoding="utf-8")
        unregistered = []
        for cmake in sorted(RENDERER.rglob("CMakeLists.txt")):
            if "tests" not in cmake.parts:
                continue
            for match in CMAKE_ADD_EXECUTABLE.finditer(cmake.read_text(encoding="utf-8")):
                target = match.group(1)
                if target not in checker:
                    unregistered.append(f"{relative(cmake)}: {target}")
        self.assertEqual(
            unregistered, [],
            "Register every renderer test executable in scripts/check_renderer.py.",
        )

    def test_no_print_calls_in_production_swift(self):
        files = swift_files([APP, EXTENSION, SHARED], exclude_prefixes=(GENERATED_BRIDGE,))
        hits = [
            f"{rel}:{line}"
            for path, rel in files
            for line in scan_code(path.read_text(encoding="utf-8"), PRINT_CALL)
        ]
        self.assertEqual(hits, [], "Log through AppLog instead of calling print() in production Swift.")

    def test_application_support_path_is_owned_by_client_paths(self):
        files = swift_files([APP, EXTENSION, SHARED], exclude_prefixes=(GENERATED_BRIDGE, *CLIENT_PATHS_OWNERS))
        hits = [
            f"{rel}:{line}"
            for path, rel in files
            for line in scan_raw_non_comments(path.read_text(encoding="utf-8"), HARDCODED_APP_SUPPORT)
        ]
        self.assertEqual(hits, [], "Derive storage paths from ClientPaths so WALLPAPER_MACHINE_HOME isolation holds.")

        lock_cfg = (SHARED / "LockScreenConfiguration.swift").read_text(encoding="utf-8")
        match = re.search(r'exchangeRelativePath\s*=\s*"([^"]+)"', lock_cfg)
        self.assertIsNotNone(match, "LockScreenConfiguration.exchangeRelativePath not found")
        entitlements = (EXTENSION / "WallpaperExtension.entitlements").read_text(encoding="utf-8")
        self.assertIn(
            f"/{match.group(1)}/", entitlements,
            "Extension/WallpaperExtension.entitlements must match LockScreenConfiguration.exchangeRelativePath.",
        )

    def test_swift_layer_boundaries(self):
        service_swiftui = [
            rel for path, rel in swift_files([APP / "Services"])
            if IMPORT_SWIFTUI.search(path.read_text(encoding="utf-8"))
        ]
        self.assertEqual(service_swiftui, [], "App/Services/ holds domain logic and must not import SwiftUI.")

        shared_swiftui = [
            rel for path, rel in swift_files([SHARED])
            if IMPORT_SWIFTUI.search(path.read_text(encoding="utf-8"))
        ]
        self.assertEqual(shared_swiftui, [], "Shared/ must stay extension-API-safe and not import SwiftUI.")

        viewmodel_views = [
            f"{rel}:{line}"
            for path, rel in swift_files([APP / "ViewModels"])
            for line in scan_code(path.read_text(encoding="utf-8"), SWIFTUI_VIEW_CONFORMANCE)
        ]
        self.assertEqual(viewmodel_views, [], "App/ViewModels/ holds observable state only, no SwiftUI Views.")

    def test_desktop_actions_go_through_desktop_actions_seam(self):
        files = swift_files(
            [APP, EXTENSION, SHARED, TESTS_UNIT],
            exclude_prefixes=(GENERATED_BRIDGE, DESKTOP_ACTIONS_OWNER),
        )
        hits = [
            f"{rel}:{line}"
            for path, rel in files
            for line in scan_code(path.read_text(encoding="utf-8"), DESKTOP_ACTION_BYPASS)
        ]
        self.assertEqual(
            hits, [],
            "Opening URLs, revealing in Finder and hiding the app must go through DesktopActions.current.",
        )

    def test_unit_tests_are_isolated_from_user_defaults_appearance_and_documents(self):
        unit_files = list(swift_files([TESTS_UNIT]))

        unexpected, stale = check_allowlisted_scan(
            unit_files, USER_DEFAULTS_STANDARD, UNIT_TEST_STANDARD_DEFAULTS_ALLOWLIST)
        self.assertEqual(unexpected, [], "Unit tests must use TemporaryDefaults, never UserDefaults.standard.")
        self.assertEqual(stale, [], "Remove clean file(s) from UNIT_TEST_STANDARD_DEFAULTS_ALLOWLIST.")

        suite_hits = [
            f"{rel}:{line}"
            for path, rel in unit_files
            if rel != TEMP_DEFAULTS_OWNER
            for line in scan_code(path.read_text(encoding="utf-8"), USER_DEFAULTS_SUITE)
        ]
        self.assertEqual(suite_hits, [], "Use TemporaryDefaults instead of raw UserDefaults(suiteName:) in Tests/Unit/.")

        appearance_hits = [
            f"{rel}:{line}"
            for path, rel in unit_files
            for line in scan_code(path.read_text(encoding="utf-8"), NSAPP_APPEARANCE)
        ]
        self.assertEqual(appearance_hits, [], "Unit tests must never touch NSApp.appearance.")

        documents_hits = [
            f"{rel}:{line}"
            for path, rel in unit_files
            for line in scan_raw_non_comments(path.read_text(encoding="utf-8"), DOCUMENTS_ACCESS)
        ]
        self.assertEqual(documents_hits, [], "Unit tests must never read or write under ~/Documents.")

    def test_control_panel_uses_typed_dialogs_empty_state_and_external_link(self):
        all_panel = list(swift_files([PANEL]))
        panel_views = [(p, r) for p, r in all_panel if not r.startswith("App/Views/ControlPanel/Model/")]

        alert_hits = [
            f"{rel}:{line}"
            for path, rel in all_panel
            if rel != PANEL_DIALOGS_OWNER
            for line in scan_code(path.read_text(encoding="utf-8"), NS_ALERT_CALL)
        ]
        self.assertEqual(alert_hits, [], "Control panel alerts must go through controller.dialogs (PanelDialogs).")

        file_panel_hits = [
            f"{rel}:{line}"
            for path, rel in panel_views
            for line in scan_code(path.read_text(encoding="utf-8"), NS_FILE_PANEL_CALL)
        ]
        self.assertEqual(file_panel_hits, [], "Panel views must not instantiate NSOpenPanel/NSSavePanel directly.")

        empty_files = [(p, r) for p, r in all_panel if r != PANEL_EMPTY_STATE_OWNER]
        unexpected_cu, stale_cu = check_allowlisted_scan(
            empty_files, CONTENT_UNAVAILABLE, CONTENT_UNAVAILABLE_ALLOWLIST)
        self.assertEqual(unexpected_cu, [], "Use PanelEmptyState instead of ContentUnavailableView in panel views.")
        self.assertEqual(stale_cu, [], "Remove migrated file(s) from CONTENT_UNAVAILABLE_ALLOWLIST.")

        unexpected_link, stale_link = check_allowlisted_scan(
            all_panel, RAW_SWIFTUI_LINK, RAW_LINK_ALLOWLIST)
        self.assertEqual(unexpected_link, [], "Use ExternalLink instead of raw SwiftUI Link() in panel views.")
        self.assertEqual(stale_link, [], "Remove migrated file(s) from RAW_LINK_ALLOWLIST.")

    def test_docs_naming_headings_index_and_readme_sync(self):
        if DOCS.exists():
            bad_names, bad_h1, unindexed = [], [], []
            index_path = DOCS / "README.md"
            index_text = index_path.read_text(encoding="utf-8") if index_path.exists() else ""
            for path in sorted(DOCS.rglob("*.md")):
                rel = path.relative_to(DOCS).as_posix()
                if rel.startswith(("archive/", "testing/archive/")):
                    continue
                if path.name != "README.md" and not DOC_FILENAME.match(path.name):
                    bad_names.append(f"docs/{rel}")
                if h1_count(path.read_text(encoding="utf-8")) != 1:
                    bad_h1.append(f"docs/{rel}")
                if rel != "README.md" and index_path.exists() and f"({rel})" not in index_text:
                    unindexed.append(f"docs/{rel}")
            self.assertEqual(bad_names, [], "Docs under docs/ must be lowercase-hyphenated.md.")
            self.assertEqual(bad_h1, [], "Every doc under docs/ must have exactly one '# ' H1 heading.")
            self.assertEqual(unindexed, [], "Every doc under docs/ must be indexed in docs/README.md.")

        readmes = [ROOT / name for name in ("README.md", "README.zh-CN.md", "README.pt-BR.md", "README.ko.md")]
        counts = {path.name: h2_count(path.read_text(encoding="utf-8")) for path in readmes if path.exists()}
        self.assertEqual(len(set(counts.values())), 1, f"Localized READMEs drifted in section count: {counts}")

    def test_script_tests_register_dataclass_modules_before_exec_module(self):
        """Python 3.14+ dataclasses fail when exec_module runs without sys.modules registration."""
        dataclass_scripts = {
            path.name
            for path in SCRIPTS.rglob("*.py")
            if "tests" not in path.parts and "@dataclass" in path.read_text(encoding="utf-8")
        }
        violations = []
        for test_file in sorted((SCRIPTS / "tests").glob("test_*.py")):
            text = test_file.read_text(encoding="utf-8")
            exec_pos = text.find("exec_module(")
            if exec_pos == -1:
                continue
            loaded_dc = [name for name in sorted(dataclass_scripts) if f'"{name}"' in text or f"'{name}'" in text]
            if not loaded_dc:
                continue
            reg_pos = text.find("sys.modules[")
            if reg_pos == -1 or reg_pos > exec_pos:
                violations.append(f"{test_file.relative_to(ROOT).as_posix()} loads {loaded_dc}")
        self.assertEqual(
            violations, [],
            "Register sys.modules[spec.name] = module before spec.loader.exec_module(module) for @dataclass scripts.",
        )


class RepoInvariantDetectorTests(unittest.TestCase):
    def test_scanners_catch_violations_and_ignore_comments_and_strings(self):
        source = """
        // print("comment")
        let s = "print(1) UserDefaults.standard NSAlert()"
        print("real")
        _ = UserDefaults.standard
        _ = NSWorkspace.shared.open(url)
        _ = NSApp.hide(nil)
        _ = NSAlert()
        _ = ContentUnavailableView("Empty", systemImage: "tray")
        _ = Link("Site", destination: url)
        """
        self.assertEqual(scan_code(source, PRINT_CALL), [4])
        self.assertEqual(scan_code(source, USER_DEFAULTS_STANDARD), [5])
        self.assertEqual(scan_code(source, DESKTOP_ACTION_BYPASS), [6, 7])
        self.assertEqual(scan_code(source, NS_ALERT_CALL), [8])
        self.assertEqual(scan_code(source, CONTENT_UNAVAILABLE), [9])
        self.assertEqual(scan_code(source, RAW_SWIFTUI_LINK), [10])

    def test_h1_counter_ignores_fenced_code(self):
        md = "# Title\n\n```sh\n# shell comment\n```\n\n## Section\n"
        self.assertEqual(h1_count(md), 1)
        self.assertEqual(h2_count(md), 1)


if __name__ == "__main__":
    unittest.main()
