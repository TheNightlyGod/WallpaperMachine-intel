#!/usr/bin/env python3
"""The dev tools check: what it reports for each tool, working, broken or absent, and its exit status."""
from collections.abc import Sequence
import contextlib
from dataclasses import dataclass, field
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
SPEC = importlib.util.spec_from_file_location("check_dev_tools", SCRIPTS / "check_dev_tools.py")
check_dev_tools = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check_dev_tools)


@dataclass
class Machine:
    """A developer machine as the script sees it: every tool installed unless a test takes one away.

    `absent` command-line tools are not on PATH, `broken` ones exit 1, `unstartable` ones cannot be
    executed; `apps` are the developer applications the selected Xcode ships.
    """

    root: Path
    absent: Sequence[str] = ()
    broken: Sequence[str] = ()
    unstartable: Sequence[str] = ()
    apps: Sequence[str] = ("Instruments", "Accessibility Inspector")
    started: list = field(default_factory=list, init=False)  # every command the check ran, with the environment it was given

    def __post_init__(self):
        self.bin = self.root / "bin"
        self.developer = self.root / "Xcode.app/Contents/Developer"
        self.applications = self.root / "Xcode.app/Contents/Applications"
        for app in self.apps:
            (self.applications / f"{app}.app").mkdir(parents=True)

    def which(self, name):
        return None if name in self.absent else str(self.bin / name)

    def run(self, command, **options):
        tool = Path(command[0]).name
        self.started.append((list(command), options.get("env")))
        if tool in self.unstartable:
            raise OSError(f"cannot execute {tool}")
        if tool in self.broken:
            return subprocess.CompletedProcess(command, 1, "", f"{tool}: failed\n")
        if tool == "xcode-select":
            return subprocess.CompletedProcess(command, 0, f"{self.developer}\n", "")
        if tool == "xcrun":
            return subprocess.CompletedProcess(command, 0, f"{self.developer}/usr/bin/{command[-1]}\n", "")
        return subprocess.CompletedProcess(command, 0, f"{tool} 1.0\n", "")


class DevToolsTests(unittest.TestCase):
    def check(self, **conditions):
        """Run the check on a machine; returns the exit status, the printed lines and the machine."""
        with tempfile.TemporaryDirectory() as directory:
            machine = Machine(Path(directory), **conditions)
            stdout = io.StringIO()
            with mock.patch.object(check_dev_tools.shutil, "which", machine.which), \
                    mock.patch.object(check_dev_tools.subprocess, "run", machine.run), \
                    mock.patch.dict(os.environ, {"MWE_GLYPHS": "ascii"}), contextlib.redirect_stdout(stdout):
                code = check_dev_tools.main()
        return code, stdout.getvalue().splitlines(), machine

    def test_a_complete_machine_passes_and_shows_where_each_tool_is(self):
        code, lines, machine = self.check()
        self.assertEqual(code, 0)
        self.assertIn(f"OK Peekaboo: {machine.bin}/peekaboo", lines)
        self.assertIn("  peekaboo 1.0", lines)
        self.assertIn(f"OK Instruments: {machine.applications}/Instruments.app", lines)
        self.assertIn(f"OK Accessibility Inspector: {machine.applications}/Accessibility Inspector.app", lines)
        self.assertIn(f"OK xctrace: {machine.developer}/usr/bin/xctrace", lines)

    def test_a_tool_that_is_not_on_path_fails_and_points_at_the_documentation(self):
        code, lines, _ = self.check(absent=("peekaboo",))
        self.assertEqual(code, 1)
        self.assertIn("MISSING Peekaboo: see docs/development-tools.md", lines)

    def test_an_installed_tool_that_cannot_report_its_version_is_a_warning_and_fails(self):
        for condition in ("broken", "unstartable"):
            with self.subTest(condition=condition):
                code, lines, machine = self.check(**{condition: ("peekaboo",)})
                self.assertEqual(code, 1)
                self.assertIn(f"WARN Peekaboo: {machine.bin}/peekaboo", lines)

    def test_a_developer_application_the_selected_xcode_lacks_fails(self):
        code, lines, machine = self.check(apps=("Instruments",))
        self.assertEqual(code, 1)
        self.assertIn(f"OK Instruments: {machine.applications}/Instruments.app", lines)
        self.assertIn(f"MISSING Accessibility Inspector: {machine.applications}/Accessibility Inspector.app", lines)

    def test_without_a_selected_xcode_the_applications_are_not_looked_for(self):
        code, lines, _ = self.check(broken=("xcode-select",))
        self.assertEqual(code, 1)
        self.assertIn("MISSING selected Xcode: xcode-select: failed", lines)
        self.assertFalse([line for line in lines if "Instruments" in line or "Accessibility Inspector" in line])

    def test_a_missing_xctrace_fails_with_what_xcrun_said(self):
        code, lines, _ = self.check(broken=("xcrun",))
        self.assertEqual(code, 1)
        self.assertIn("MISSING xctrace: xcrun: failed", lines)

    def test_the_codescene_cli_is_reported_like_any_other_command_line_tool(self):
        code, lines, machine = self.check()
        self.assertEqual(code, 0)
        self.assertIn(f"OK CodeScene CLI: {machine.bin}/cs", lines)
        self.assertIn("  cs 1.0", lines)
        code, lines, _ = self.check(absent=("cs",))
        self.assertEqual(code, 1)
        self.assertIn("MISSING CodeScene CLI: see docs/development-tools.md", lines)
        code, lines, machine = self.check(broken=("cs",))
        self.assertEqual(code, 1)
        self.assertIn(f"WARN CodeScene CLI: {machine.bin}/cs", lines)

    def test_cs_is_only_asked_for_its_version_and_not_to_look_for_updates(self):
        _, _, machine = self.check()
        asked = [(command, environment) for command, environment in machine.started if Path(command[0]).name == "cs"]
        self.assertEqual([command for command, _ in asked], [[f"{machine.bin}/cs", "version"]])
        self.assertEqual(asked[0][1]["CS_DISABLE_VERSION_CHECK"], "1")


if __name__ == "__main__":
    unittest.main()
