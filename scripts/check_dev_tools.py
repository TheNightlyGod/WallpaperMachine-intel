#!/usr/bin/env python3
"""Check optional developer tools without opening apps or accessing the desktop."""
import os
from pathlib import Path
import shutil
import subprocess
from typing import NamedTuple

from lib.glyphs import markers


class PathTool(NamedTuple):
    """A command-line tool looked up on PATH."""

    name: str
    executable: str
    version: tuple  # the arguments that make it print its version
    environment: dict  # what that command needs set


PATH_TOOLS = (
    PathTool("Peekaboo", "peekaboo", ("--version",), {}),
    # Without the variable, `cs version` first asks the network whether a newer CLI exists.
    PathTool("CodeScene CLI", "cs", ("version",), {"CS_DISABLE_VERSION_CHECK": "1"}),
)


def output(command, environment=None):
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=15,
                                env={**os.environ, **environment} if environment else None)
    except (OSError, subprocess.TimeoutExpired) as error:
        return None, str(error)
    return result.returncode, (result.stdout + result.stderr).strip()


def path_tool_works(mark, tool):
    """Report where a command-line tool is and what version it prints; False when it is absent or broken."""
    path = shutil.which(tool.executable)
    if not path:
        print(f"{mark.missing} {tool.name}: see docs/development-tools.md")
        return False
    code, version = output([path, *tool.version], tool.environment)
    print(f"{mark.ok if code == 0 else mark.warn} {tool.name}: {path}\n  {version}")
    return code == 0


def main():
    mark = markers()
    missing = [tool.name for tool in PATH_TOOLS if not path_tool_works(mark, tool)]

    code, developer = output(["xcode-select", "-p"])
    if code == 0:
        developer_path = Path(developer)
        for name, path in [
            ("Instruments", developer_path.parent / "Applications/Instruments.app"),
            ("Accessibility Inspector", developer_path.parent / "Applications/Accessibility Inspector.app"),
        ]:
            present = path.is_dir()
            print(f"{(mark.ok if present else mark.missing)} {name}: {path}")
            if not present:
                missing.append(name)
    else:
        print(f"{mark.missing} selected Xcode: {developer}")
        missing.append("Xcode")

    code, trace = output(["xcrun", "--find", "xctrace"])
    print(f"{mark.ok if code == 0 else mark.missing} xctrace: {trace}")
    if code != 0:
        missing.append("xctrace")

    print("\nNo apps opened, screenshots taken, permissions requested, or desktop actions performed.")
    print("Permissions, live capture, GPU profiling, and visual correctness remain unverified.")
    return 1 if missing else 0


if __name__ == "__main__":
    raise SystemExit(main())
