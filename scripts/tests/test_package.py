#!/usr/bin/env python3
"""Unit tests for scripts/package.py: the minimum macOS a packaged bundle can claim, how warnings are shown, how it signs,
and the order of the whole pipeline."""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import io
import itertools
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import NamedTuple
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import check_licenses  # noqa: E402
import notices  # noqa: E402
import package  # noqa: E402
from lib.paths import BUILD

MARK = package.MARK


class RaisedMinimumTests(unittest.TestCase):
    def test_libraries_at_or_below_the_target_keep_it(self):
        floor, newer = package.raised_minimum("15.0", {"liblz4.1.dylib": "14.0", "libqjs.0.dylib": "15.0"})
        self.assertEqual(floor, "15.0")
        self.assertEqual(newer, {})

    def test_the_newest_library_sets_the_floor(self):
        floor, newer = package.raised_minimum("15.0", {"libqjs.0.dylib": "26.0", "libfreetype.6.dylib": "27.0", "liblz4.1.dylib": "14.0"})
        self.assertEqual(floor, "27.0")
        self.assertEqual(newer, {"libqjs.0.dylib": "26.0", "libfreetype.6.dylib": "27.0"})

    def test_versions_compare_numerically(self):
        floor, newer = package.raised_minimum("15.0", {"libfreetype.6.dylib": "15.10"})
        self.assertEqual(floor, "15.10")
        self.assertEqual(list(newer), ["libfreetype.6.dylib"])


def otool_listing(file, *loads):
    """`otool -L` output: the header line, then one load command per line."""
    return "\n".join([f"{file}:", *(f"\t{load}" for load in loads)]) + "\n"


def rpath_listing(file, *paths):
    """`otool -l` output cut to its LC_RPATH load commands, one per path."""
    return f"{file}:\n" + "".join(f"Load command {index}\n          cmd LC_RPATH\n      cmdsize 48\n         path {path} (offset 12)\n"
                                  for index, path in enumerate(paths))


class SystemLibraryTests(unittest.TestCase):
    """Which system libraries the bundle may load unconditionally on its oldest macOS."""

    prefix = Path("/opt/homebrew")
    app = Path("/build/WallpaperMachine.app/Contents/MacOS/WallpaperMachine")
    library = prefix / "opt/sample/lib/libsample.6.dylib"

    def unavailable(self, listings):
        with mock.patch.object(package, "output", lambda args: listings[Path(args[-1])]):
            return package.unavailable_system_libraries([self.app], [self.library], self.prefix)

    def test_a_bundled_library_that_loads_a_newer_system_library_stops_packaging(self):
        listings = {
            self.app: otool_listing(self.app, f"{self.library} (compatibility version 27.0.0, current version 27.7.0)"),
            self.library: otool_listing(
                self.library,
                f"{self.library} (compatibility version 27.0.0, current version 27.7.0)",
                "/usr/lib/libz.1.dylib (compatibility version 1.0.0, current version 1.2.12)",
                "/usr/lib/libhvf.dylib (compatibility version 0.0.0, current version 0.0.0)",
                "/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1351.0.0)"),
        }
        self.assertEqual(self.unavailable(listings), ["libsample.6.dylib: /usr/lib/libhvf.dylib"])

    def test_a_weak_load_may_name_a_library_the_oldest_macos_lacks(self):
        listings = {
            self.app: otool_listing(self.app),
            self.library: otool_listing(
                self.library, "/usr/lib/libhvf.dylib (compatibility version 0.0.0, current version 0.0.0, weak)"),
        }
        self.assertEqual(self.unavailable(listings), [])

    def test_only_the_apps_own_executables_may_load_frameworks_and_the_swift_runtime(self):
        frameworks = ["/System/Library/Frameworks/Metal.framework/Versions/A/Metal (compatibility version 1.0.0, current version 370.64.2)",
                      "/usr/lib/swift/libswiftCore.dylib (compatibility version 1.0.0, current version 6.2.0)",
                      "@rpath/libsample.6.dylib (compatibility version 27.0.0, current version 27.7.0)"]
        listings = {self.app: otool_listing(self.app, *frameworks), self.library: otool_listing(self.library, *frameworks)}
        self.assertEqual(self.unavailable(listings), [
            "libsample.6.dylib: /System/Library/Frameworks/Metal.framework/Versions/A/Metal",
            "libsample.6.dylib: /usr/lib/swift/libswiftCore.dylib",
        ])

    def test_the_app_may_not_load_an_unlisted_library_from_usr_lib_either(self):
        listings = {
            self.app: otool_listing(self.app, "/usr/lib/libhvf.dylib (compatibility version 0.0.0, current version 0.0.0)"),
            self.library: otool_listing(self.library),
        }
        self.assertEqual(self.unavailable(listings), ["WallpaperMachine: /usr/lib/libhvf.dylib"])


class ResolveLibrariesTests(unittest.TestCase):
    """The Homebrew closure the app bundles, read from fake load commands."""

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        root = Path(self.scratch.name).resolve()
        self.prefix = root / "homebrew"
        self.app = root / "build/WallpaperMachine.app/Contents/MacOS/WallpaperMachine"
        self.freetype = self.prefix / "opt/freetype/lib/libfreetype.6.dylib"
        self.decoder = self.prefix / "opt/brotli/lib/libbrotlidec.1.dylib"
        self.common = self.prefix / "opt/brotli/lib/libbrotlicommon.1.dylib"
        for file in (self.app, self.freetype, self.decoder, self.common):
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(b"")
        self.loads = {
            self.app: [str(self.freetype), "@rpath/libswiftCore.dylib"],
            self.freetype: [str(self.decoder)],
            # brotli's decoder loads its sibling through @rpath and its own @loader_path rpath.
            self.decoder: ["@rpath/libbrotlicommon.1.dylib"],
            self.common: [],
        }
        self.rpaths = {self.decoder: ["@loader_path/../lib"]}

    def tearDown(self):
        self.scratch.cleanup()

    def resolve(self):
        with mock.patch.object(package, "dependencies", lambda file: self.loads[Path(file).resolve()]), \
             mock.patch.object(package, "rpaths", lambda file: self.rpaths.get(Path(file).resolve(), [])):
            return package.resolve_libraries([self.app], [], self.prefix)

    def test_a_keg_library_loaded_through_its_own_rpath_is_bundled(self):
        libraries = self.resolve()
        self.assertEqual(sorted(libraries), ["libbrotlicommon.1.dylib", "libbrotlidec.1.dylib", "libfreetype.6.dylib"])
        self.assertEqual(libraries["libbrotlicommon.1.dylib"], self.common.resolve())

    def test_an_app_already_relocated_by_an_earlier_run_is_refused(self):
        self.loads[self.app] = ["@rpath/libfreetype.6.dylib"]
        with self.assertRaisesRegex(package.PackagingError, "fresh, unrelocated"):
            self.resolve()

    def test_a_present_xcode_embedded_framework_is_not_a_relocated_homebrew_dylib(self):
        frameworks = self.app.parent.parent / "Frameworks"
        name = "Sparkle.framework/Versions/B/Sparkle"
        self.loads[self.app] = [f"@rpath/{name}"]
        with mock.patch.object(package, "dependencies", lambda file: self.loads[file]):
            with self.assertRaises(package.PackagingError):
                package.resolve_libraries([self.app], [], self.prefix, frameworks)
            (frameworks / name).parent.mkdir(parents=True)
            (frameworks / name).touch()
            self.assertEqual(package.resolve_libraries([self.app], [], self.prefix, frameworks), {})

    def test_an_rpath_that_leaves_the_homebrew_prefix_is_not_followed(self):
        outside = Path(self.scratch.name).resolve() / "elsewhere/lib"
        outside.mkdir(parents=True)
        (outside / "libbrotlicommon.1.dylib").write_bytes(b"")
        self.rpaths[self.decoder] = [str(outside)]
        with self.assertRaisesRegex(package.PackagingError, "libbrotlicommon"):
            self.resolve()


class RelocateTests(unittest.TestCase):
    """What `relocate` asks `install_name_tool` to do to one file, for each kind of LC_RPATH entry the file holds."""

    prefix = Path("/opt/homebrew")
    file = Path("/build/WallpaperMachine.app/Contents/Frameworks/libfreetype.6.dylib")
    bundle = "@executable_path/../Frameworks"
    loads = ("@rpath/libfreetype.6.dylib", f"{prefix}/opt/libpng/lib/libpng16.16.dylib", f"{prefix}/opt/brotli/lib/libbrotlidec.1.dylib",
             "/usr/lib/libSystem.B.dylib", "@rpath/libswiftCore.dylib")

    def command(self, *arguments):
        return ("install_name_tool", *arguments, self.file)

    def relocated(self, *rpaths):
        """The commands run on the file, each run of `-delete_rpath` sorted: `relocate` deletes in no fixed order."""
        commands = []
        listings = {("otool", "-L", self.file): otool_listing(self.file, *(f"{load} (compatibility version 1.0.0, current version 1.0.0)"
                                                                          for load in self.loads)),
                    ("otool", "-l", self.file): rpath_listing(self.file, *rpaths)}
        with mock.patch.object(package, "output", lambda args: listings[tuple(args)]), \
                mock.patch.object(package, "run", lambda args: commands.append(tuple(args))):
            package.relocate(self.file, self.prefix, self.bundle)
        runs = itertools.groupby(commands, key=lambda command: command[1] == "-delete_rpath")
        return [command for deleting, run in runs for command in (sorted(run) if deleting else run)]

    def test_homebrew_loads_are_renamed_and_only_homebrew_and_build_tree_rpaths_give_way_to_the_bundle_s(self):
        renamed = [self.command("-change", f"{self.prefix}/opt/libpng/lib/libpng16.16.dylib", "@rpath/libpng16.16.dylib"),
                   self.command("-change", f"{self.prefix}/opt/brotli/lib/libbrotlidec.1.dylib", "@rpath/libbrotlidec.1.dylib")]
        homebrew, build_tree = f"{self.prefix}/lib", f"{package.ROOT}/Renderer/target/release"
        for rpaths, rewritten in (
            ((), [self.command("-add_rpath", self.bundle)]),
            ((self.bundle,), []),
            ((homebrew,), [self.command("-delete_rpath", homebrew), self.command("-add_rpath", self.bundle)]),
            (("/usr/lib/swift",), [self.command("-add_rpath", self.bundle)]),
            # Each entry is deleted once, however often it is listed; the bundle's own keeps its place.
            (("/usr/lib/swift", homebrew, build_tree, f"{self.prefix}/opt/brotli/lib", homebrew, self.bundle),
             sorted([self.command("-delete_rpath", path) for path in (homebrew, build_tree, f"{self.prefix}/opt/brotli/lib")])),
            (("/usr/lib/swift", homebrew, build_tree),
             [*sorted(self.command("-delete_rpath", path) for path in (homebrew, build_tree)), self.command("-add_rpath", self.bundle)]),
        ):
            with self.subTest(rpaths=rpaths):
                self.assertEqual(self.relocated(*rpaths), renamed + rewritten)


class ReportTests(unittest.TestCase):
    def test_a_warning_seen_by_both_the_bundle_and_the_image_check_prints_once(self):
        reported = set()
        with contextlib.redirect_stdout(io.StringIO()) as output:
            package.report(["extension adds get-task-allow"], reported)
            package.report(["extension adds get-task-allow", "image adds another key"], reported)
        lines = output.getvalue().splitlines()
        self.assertEqual(len(lines), 2)
        self.assertTrue(lines[0].endswith("extension adds get-task-allow"))
        self.assertTrue(lines[1].endswith("image adds another key"))


def noticeset(*, missing=()):
    found = [notices.Notice("cfg-if", "1.0.4", "MIT", ("MIT",), "cargo registry", (("LICENSE-MIT", "MIT text"),))]
    absent = [notices.Notice(name, "1.0.0", "MIT", ("MIT",), "cargo registry", (), ("MIT",)) for name in missing]
    result = notices.NoticeSet(found + absent)
    result.text = "THIRD-PARTY NOTICES\n"
    return result


class ThirdPartyNoticesTests(unittest.TestCase):
    def generate(self, require=False, **patch):
        patch = patch or {"return_value": noticeset()}
        with mock.patch.object(notices, "generate", **patch) as generate, \
                mock.patch.object(check_licenses, "cargo_environment", return_value={}), \
                contextlib.redirect_stdout(io.StringIO()) as stdout:
            text = package.third_party_notices(Path("/nonexistent/WallpaperMachine.app"), require)
        return text, stdout.getvalue(), generate

    def test_the_generated_text_is_returned_for_the_bundle(self):
        text, stdout, generate = self.generate()
        self.assertEqual(text, "THIRD-PARTY NOTICES\n")
        self.assertIn("1 components, 1 with license text, 0 without", stdout)
        self.assertEqual(generate.call_args.args[0].app, Path("/nonexistent/WallpaperMachine.app"))

    def test_a_tool_failure_stops_packaging(self):
        with self.assertRaisesRegex(package.PackagingError, "could not be generated: cargo tree failed"):
            self.generate(side_effect=check_licenses.ToolError("cargo tree failed"))

    def test_an_empty_closure_stops_packaging(self):
        with self.assertRaisesRegex(package.PackagingError, "closure is empty"):
            self.generate(return_value=notices.NoticeSet([]))

    def test_a_missing_license_text_is_named_and_does_not_stop_packaging_by_default(self):
        text, stdout, _ = self.generate(return_value=noticeset(missing=["objc2", "uniffi"]))
        self.assertEqual(text, "THIRD-PARTY NOTICES\n")
        self.assertIn("LICENSE TEXT NOT FOUND for 2 of 3 components: objc2 1.0.0, uniffi 1.0.0", stdout)

    def test_a_missing_license_text_stops_packaging_when_required(self):
        with self.assertRaisesRegex(package.PackagingError, "LICENSE TEXT NOT FOUND for 1 of 2 components: objc2 1.0.0"):
            self.generate(True, return_value=noticeset(missing=["objc2"]))


class WriteLicensesTests(unittest.TestCase):
    def test_the_notices_file_lands_in_resources_and_replaces_an_older_one(self):
        with tempfile.TemporaryDirectory() as directory:
            resources = Path(directory)
            (resources / "THIRD-PARTY-NOTICES.txt").write_text("old")
            package.write_licenses(resources, {}, "new notices\n")
            self.assertEqual((resources / "THIRD-PARTY-NOTICES.txt").read_text(), "new notices\n")
            self.assertTrue((resources / "LICENSING.md").is_file())


# What `security find-identity -v -p codesigning` prints: valid identities only, so an
# untrusted self-signed certificate is not among them.
IDENTITIES = """  1) B3AD765B2043BDF58E95C0C7376B4B6505BB8EDA "Apple Development: someone@example.com (C5762C9UB8)"
  2) A26B5696707B23C51F8EB8501A941787F8F9A7CB "Developer ID Application: Example Maintainer (ABCDE12345)"
     2 valid identities found
"""
# After a renewal: the old certificate and the new one share their name.
RENEWED = """  1) A26B5696707B23C51F8EB8501A941787F8F9A7CB "Developer ID Application: Example Maintainer (ABCDE12345)"
  2) 0F1E2D3C4B5A69788796A5B4C3D2E1F00F1E2D3C "Developer ID Application: Example Maintainer (ABCDE12345)"
     2 valid identities found
"""


class SigningTests(unittest.TestCase):
    def signing(self, identity, listing=IDENTITIES):
        return package.signing_for(identity, listing)

    def test_a_developer_id_is_signed_for_notarization(self):
        for identity in ("Developer ID Application", "Developer ID Application: Example Maintainer (ABCDE12345)",
                         "a26b5696707b23c51f8eb8501a941787f8f9a7cb"):
            signing = self.signing(identity)
            self.assertTrue(signing.developer_id, identity)
            self.assertEqual(signing.options(), ["--timestamp", "--options", "runtime"])

    def test_an_identity_that_is_not_listed_runs_without_the_hardened_runtime(self):
        signing = self.signing("WallpaperMachine Code Signing")
        self.assertFalse(signing.developer_id)
        self.assertNotIn("runtime", signing.options())

    def test_an_identity_matching_several_certificates_stops_packaging_and_lists_them(self):
        with self.assertRaises(package.PackagingError) as raised:
            self.signing("Developer ID Application", RENEWED)
        self.assertIn("A26B5696707B23C51F8EB8501A941787F8F9A7CB", str(raised.exception))
        self.assertIn("0F1E2D3C4B5A69788796A5B4C3D2E1F00F1E2D3C", str(raised.exception))
        with self.assertRaises(package.PackagingError):
            self.signing("(")

    def test_a_sha1_picks_one_of_two_certificates_with_the_same_name(self):
        self.assertTrue(self.signing("0F1E2D3C4B5A69788796A5B4C3D2E1F00F1E2D3C", RENEWED).developer_id)

    def test_an_unknown_identity_is_not_a_developer_id(self):
        self.assertFalse(self.signing("Developer ID Installer").developer_id)

    def test_ad_hoc_needs_no_keychain(self):
        signing = package.signing_for("-", listing="unreadable")
        self.assertEqual((signing.identity, signing.developer_id), ("-", False))
        self.assertNotIn("runtime", signing.options())

    def test_notarizing_without_a_developer_id_stops_before_the_bundle_is_read(self):
        args = argparse.Namespace(sign_identity="-", notarize="WallpaperMachine Notary", notary_keychain=None,
                                  configuration="Release")
        with mock.patch.object(package, "app_bundle") as app_bundle, \
                self.assertRaisesRegex(package.PackagingError, "Developer ID"):
            package.package(args)
        app_bundle.assert_not_called()


class ImageContractTests(unittest.TestCase):
    def test_sparkle_helpers_are_signed_before_the_framework_without_the_host_or_extension_entitlements(self):
        framework = Path("Sparkle.framework")
        identity = package.Signing("test", developer_id=True)
        with mock.patch.object(package, "sign") as sign:
            package.sign_framework(framework, identity)
        pieces = [framework / relative for relative in package.bundle_contract.SPARKLE_HELPERS]
        self.assertEqual(sign.call_args_list, [mock.call(piece, identity) for piece in [*pieces, framework]])

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS codesign")
    def test_sparkle_distribution_helpers_keep_valid_signatures_and_lose_upstream_entitlements(self):
        signer = Path(os.environ.get("SPARKLE_TEST_SIGN_UPDATE", BUILD / "SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"))
        distribution = signer.parent.parent / "Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
        if not distribution.is_dir():
            self.skipTest("needs the resolved Sparkle framework")
        with tempfile.TemporaryDirectory() as directory:
            framework = Path(directory) / "Sparkle.framework"
            subprocess.run(["ditto", "--noextattr", "--norsrc", distribution, framework], check=True)
            package.sign_framework(framework, package.Signing("-"))
            subprocess.run(["codesign", "--verify", "--deep", "--strict", framework], check=True)
            for helper in package.bundle_contract.SPARKLE_HELPERS:
                self.assertEqual(package.bundle_contract.read_entitlements(framework / helper), {}, helper)

    def test_a_notarized_image_must_carry_the_ticket_on_its_app(self):
        with mock.patch.object(package.notary, "check_stapled") as stapled, \
                mock.patch.object(package.bundle_contract, "verify_bundle", return_value=["warning"]) as contract:
            self.assertEqual(package.image_contract(True)(Path("/Volumes/x/WallpaperMachine.app")), ["warning"])
        stapled.assert_called_once()
        contract.assert_called_once()

    def test_an_image_that_was_not_notarized_is_held_to_the_bundle_contract_only(self):
        self.assertIs(package.image_contract(False), package.bundle_contract.verify_bundle)


VERSION = "1.2.3"
APP = "WallpaperMachine.app"
IMAGE = package.dmg.image_name(VERSION)
FRAMEWORKS = "Contents/Frameworks"
EXTENSION = "Contents/Extensions/WallpaperMachineExtension.appex"
LICENSES = "Contents/Resources/Licenses"
SYSTEM = "/usr/lib/libSystem.B.dylib"
# The real copy, kept for the stand-in that confines `--install` to the test's own folder.
COPYTREE = shutil.copytree
# The arguments of scripts/package.py for a Release build when no option is given.
ARGUMENTS = {"configuration": "Release", "install": False, "check": False, "require_deployment_target": False,
             "require_notices": False, "sign_identity": "-", "notarize": None, "notary_keychain": None,
             "sparkle_archive": False}
# The options of a notarized release: the Developer ID of IDENTITIES and a stored notary profile.
RELEASE = {"sign_identity": "Developer ID Application", "notarize": "Notary"}
# What each `install_name_tool` operation does to a file's load commands.
REWRITES = {
    "-id": lambda commands, name: commands.update(id=name),
    "-change": lambda commands, old, new: commands.update(loads=[new if load == old else load for load in commands["loads"]]),
    "-delete_rpath": lambda commands, path: commands["rpaths"].remove(path),
    "-add_rpath": lambda commands, path: commands["rpaths"].append(path),
}


def write_commands(file, **commands):
    """A stand-in Mach-O file: its load commands as JSON, so a copy of it loads what the original does."""
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(json.dumps({"id": "", "loads": [], "rpaths": [], "minos": "15.0", **commands}))


def read_commands(file):
    return json.loads(Path(file).read_text())


def edit_commands(file, **changes):
    """Change a stand-in Mach-O file, a read-only Homebrew one included."""
    mode = file.stat().st_mode
    file.chmod(mode | 0o200)
    write_commands(file, **{**read_commands(file), **changes})
    file.chmod(mode)


def tree(root):
    """Everything under `root` by its path from there: a file with its bytes, a directory with None."""
    return {path.relative_to(root).as_posix(): path.read_bytes() if path.is_file() else None for path in sorted(root.rglob("*"))}


class Signature(NamedTuple):
    """How the stand-in codesign was asked to sign one item."""

    identity: str
    hardened_runtime: bool
    secure_timestamp: bool


class Tools:
    """Stands in for everything `package(args)` starts, and notes what happens in order.

    `steps` holds (tool, action, target) for every command that was run, for the stand-ins of the disk
    image, of notarization and of the bundle contract, and for every file that appeared or changed on
    disk between two of them (those are listed by path, not in the order they were written). A target is
    named relative to the bundle, or by its file name outside it. An action is what the tool was asked to
    do, read from its arguments the way the tool reads them, never the argument string. `asked` holds
    (tool, target) for what was only read, the lookup of the built bundle included, and `signed` how each
    item was last signed.
    """

    def __init__(self, app, prefix):
        self.app = app
        self.steps, self.asked, self.signed, self.seen = [], [], {}, {}
        self.warnings = []  # what each bundle contract check returns, the first check first
        self.failing = {}  # "notices" or "image inputs": the error that stand-in raises instead
        self.answers = {"security": lambda *_: IDENTITIES, "brew": lambda *_: f"{prefix}\n", "otool": self.otool,
                        "vtool": self.vtool, "PlistBuddy": self.plist_value}
        self.effects = {"install_name_tool": self.install_name_tool, "PlistBuddy": self.plist_set, "codesign": self.codesign}

    def name(self, path):
        """A path as a step shows it: relative to the bundle inside it, otherwise its file name."""
        path = Path(path)
        if self.app not in path.parents:
            return path.name
        relative = path.relative_to(self.app).as_posix()
        return LICENSES if relative.startswith(f"{LICENSES}/") else relative

    def disk(self):
        """The bundle and what lies beside it, as `tree` shows them."""
        return tree(self.app.parent)

    def look(self):
        """Note the files that appeared or changed on disk since the last step."""
        now = self.disk()
        written = [self.name(self.app.parent / path) for path, content in now.items() if content is not None and self.seen.get(path) != content]
        self.steps += [("disk", "write", name) for name in dict.fromkeys(written)]
        self.seen = now

    def note(self, tool, action, target):
        self.look()
        self.steps.append((tool, action, self.name(target)))

    def stop(self, stand_in):
        if stand_in in self.failing:
            raise self.failing[stand_in]

    def bundle(self, configuration):
        self.asked.append(("app_bundle", ""))
        return self.app

    def output(self, args):
        tool, *arguments = map(str, args)
        self.asked.append((Path(tool).name, self.name(arguments[-1]) if arguments[-1].startswith("/") else ""))
        return self.answers[Path(tool).name](*arguments)

    def otool(self, option, file):
        commands = read_commands(file)
        if option == "-L":
            names = filter(None, [commands["id"], *commands["loads"]])
            return otool_listing(file, *(f"{name} (compatibility version 1.0.0, current version 1.0.0)" for name in names))
        return "".join(f"Load command {index}\n          cmd LC_RPATH\n      cmdsize 48\n         path {path} (offset 12)\n"
                       for index, path in enumerate(commands["rpaths"]))

    def vtool(self, _, file):
        return f"{file}:\nLoad command 10\n      cmd LC_BUILD_VERSION\n    minos {read_commands(file)['minos']}\n"

    def plist_value(self, _, command, file):
        return f"{plistlib.loads(Path(file).read_bytes())[command.removeprefix('Print :')]}\n"

    def run(self, args):
        tool, *arguments, target = map(str, args)
        self.effects[Path(tool).name](arguments, Path(target))
        self.seen = self.disk()

    def install_name_tool(self, arguments, file):
        commands, operations = read_commands(file), iter(arguments)
        for operation in operations:
            self.note("install_name_tool", operation.removeprefix("-"), file)
            REWRITES[operation](commands, *(next(operations) for _ in range(2 if operation == "-change" else 1)))
        file.write_text(json.dumps(commands))

    def plist_set(self, arguments, file):
        self.note("PlistBuddy", arguments[-1], file)
        key, value = arguments[-1].removeprefix("Set :").split(" ", 1)
        file.write_bytes(plistlib.dumps({**plistlib.loads(file.read_bytes()), key: value}))

    def codesign(self, arguments, target):
        follows = dict(zip(arguments, arguments[1:]))  # each argument to the one after it
        if "--verify" in arguments:
            self.note("codesign", " ".join(["verify", *sorted(set(arguments) - {"--verify"})]), target)
            return
        entitlements = follows.get("--entitlements")
        self.note("codesign", f"sign with {Path(entitlements).name}" if entitlements else "sign", target)
        self.signed[self.name(target)] = Signature(follows["--sign"], follows.get("--options") == "runtime", "--timestamp" in arguments)

    def generate(self, options, environment=None):
        self.stop("notices")
        return noticeset()

    def check_inputs(self, icon=None):
        self.stop("image inputs")

    def build(self, app, image, name, icon=None):
        self.note("dmg", "build", image)
        image.write_text(f"{name}\n")
        self.seen = self.disk()
        return image

    def verify(self, image, version, **checks):
        """As `dmg.verify` does: hold the app in the image to the contract, then describe it and cut the archive asked for."""
        self.note("dmg", "verify", image)
        warnings = checks["contract"](self.app)
        checks["metadata"].update(version=version)
        if checks["archive"]:
            checks["archive"].write_text("the app in the verified image\n")
        return warnings

    def notarize(self, path, credentials):
        self.note("notary", "notarize", path)
        if path.is_file():
            # Stapling the ticket changes a disk image's bytes.
            path.write_bytes(path.read_bytes() + b"ticket\n")
            self.seen = self.disk()

    def check_stapled(self, app):
        self.note("notary", "check_stapled", app)

    def verify_bundle(self, app):
        self.note("bundle_contract", "verify_bundle", app)
        return self.warnings.pop(0) if self.warnings else []


class PipelineTests(unittest.TestCase):
    """`package(args)` from start to finish on a stand-in bundle: what it does, and in which order."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.scratch = root = Path(scratch.name).resolve()
        self.prefix, self.home, self.app = root / "homebrew", root / "home", root / "products" / APP
        self.home.mkdir()
        self.libpng = self.brew("libpng", "1.6.50", "libpng16.16.dylib")
        self.freetype = self.brew("freetype", "2.14.1", "libfreetype.6.dylib", str(self.libpng))
        self.binary = self.app / "Contents/MacOS/WallpaperMachine"
        self.extension_binary = self.app / EXTENSION / "Contents/MacOS/WallpaperMachineExtension"
        write_commands(self.binary, rpaths=["/usr/lib/swift", f"{package.ROOT}/Renderer/target/release"],
                       loads=[str(self.freetype), "@rpath/Sparkle.framework/Versions/B/Sparkle", "@rpath/libswiftCore.dylib", SYSTEM])
        write_commands(self.extension_binary, rpaths=[f"{self.prefix}/lib"], loads=[str(self.libpng), SYSTEM])
        (self.app / "Contents/Info.plist").write_bytes(
            plistlib.dumps({"CFBundleShortVersionString": VERSION, "LSMinimumSystemVersion": "15.0"}))
        # What Xcode puts in the bundle: the two notices from project.yml and the Sparkle framework.
        placed = {"Contents/Resources/LICENSE": (package.THIRD_PARTY / "mediaremote-adapter/LICENSE").read_bytes(),
                  f"{EXTENSION}/Contents/Resources/Phosphene-LICENSE.txt": (package.ROOT / "Extension/Phosphene-LICENSE.txt").read_bytes()}
        for piece in ("Versions/B/Sparkle", *package.bundle_contract.SPARKLE_HELPERS):
            placed[f"{FRAMEWORKS}/Sparkle.framework/{piece}"] = b""
        for relative, content in placed.items():
            (self.app / relative).parent.mkdir(parents=True, exist_ok=True)
            (self.app / relative).write_bytes(content)
        self.tools = Tools(self.app, self.prefix)

    def brew(self, formula, version, library, *loads):
        """Install a formula's library as Homebrew does: read-only in its keg, loaded through `opt/<formula>`."""
        keg = self.prefix / "Cellar" / formula / version
        installed = self.prefix / "opt" / formula / "lib" / library
        write_commands(keg / "lib" / library, id=str(installed), loads=[*loads, SYSTEM])
        (keg / "lib" / library).chmod(0o444)
        (keg / "LICENSE").write_text(f"{formula} license\n")
        (self.prefix / "opt").mkdir(exist_ok=True)
        (self.prefix / "opt" / formula).symlink_to(keg)
        return installed

    def embed_nothing(self):
        """Make the bundle one whose build embedded no framework: no Sparkle, and so no Contents/Frameworks."""
        shutil.rmtree(self.app / FRAMEWORKS)
        edit_commands(self.binary, loads=[str(self.freetype), "@rpath/libswiftCore.dylib", SYSTEM])

    def copytree(self, source, destination, *arguments, **options):
        """`shutil.copytree`, for a destination in the test's own folder only: `--install` must never reach a real home."""
        if self.scratch not in Path(destination).parents:
            raise AssertionError(f"package(args) would copy {Path(source).name} outside the test's folder: {destination}")
        return COPYTREE(source, destination, *arguments, **options)

    def package(self, **options):
        """Run `package(args)` on the bundle with the stand-in tools and a home of its own; returns the lines it printed."""
        tools = self.tools
        tools.seen = tools.disk()  # what the test arranged is not a step
        with mock.patch.multiple(package, output=tools.output, run=tools.run, app_bundle=tools.bundle), \
                mock.patch.multiple(package.dmg, check_inputs=tools.check_inputs, build=tools.build, verify=tools.verify), \
                mock.patch.multiple(package.notary, notarize=tools.notarize, check_stapled=tools.check_stapled), \
                mock.patch.object(package.bundle_contract, "verify_bundle", tools.verify_bundle), \
                mock.patch.object(notices, "generate", tools.generate), \
                mock.patch.object(check_licenses, "cargo_environment", return_value={}), \
                mock.patch.dict(os.environ, HOME=str(self.home)), \
                mock.patch.object(shutil, "copytree", self.copytree), \
                contextlib.redirect_stdout(io.StringIO()) as stdout:
            try:
                package.package(argparse.Namespace(**{**ARGUMENTS, **options}))
            finally:
                tools.look()
        return stdout.getvalue().splitlines()

    def test_check_runs_the_preflight_and_leaves_the_bundle_as_it_was(self):
        before = self.tools.disk()
        lines = self.package(check=True)
        self.assertEqual(self.tools.steps, [])
        self.assertEqual(self.tools.disk(), before)
        self.assertEqual(lines[-3:], [f"{MARK.ok} freetype 2.14.1: libfreetype.6.dylib",
                                      f"{MARK.ok} libpng 1.6.50: libpng16.16.dylib",
                                      f"{MARK.ok} Preflight passed; bundle left unchanged: {self.app}"])

    def test_check_makes_no_frameworks_directory_in_a_bundle_that_has_none(self):
        self.embed_nothing()
        before = self.tools.disk()
        self.package(check=True)
        self.assertEqual(self.tools.disk(), before)

    def test_an_ad_hoc_build_is_embedded_licensed_signed_inside_out_imaged_and_only_then_hashed(self):
        self.package()
        binary, extension_binary = "Contents/MacOS/WallpaperMachine", f"{EXTENSION}/Contents/MacOS/WallpaperMachineExtension"
        freetype, libpng, sparkle = (f"{FRAMEWORKS}/{name}" for name in ("libfreetype.6.dylib", "libpng16.16.dylib", "Sparkle.framework"))
        payload = ("Imported-Renderer-GPL-2.0-LICENSE.txt", "LICENSING.md", "Licenses", "THIRD-PARTY-NOTICES.txt",
                   "WallpaperMachine-LICENSE.txt", "provenance.json")
        self.assertEqual(self.tools.steps, [
            # Each Homebrew library is copied in and renamed for the bundle.
            ("disk", "write", freetype),
            ("install_name_tool", "id", freetype),
            ("disk", "write", libpng),
            ("install_name_tool", "id", libpng),
            # The app, the libraries and the extension then load them from the bundle.
            ("install_name_tool", "change", binary),
            ("install_name_tool", "delete_rpath", binary),
            ("install_name_tool", "add_rpath", binary),
            ("install_name_tool", "change", freetype),
            ("install_name_tool", "add_rpath", freetype),
            ("install_name_tool", "add_rpath", libpng),
            ("install_name_tool", "change", extension_binary),
            ("install_name_tool", "delete_rpath", extension_binary),
            ("install_name_tool", "add_rpath", extension_binary),
            # The license payload.
            *(("disk", "write", f"Contents/Resources/{name}") for name in payload),
            # Signatures inside out: libraries, Sparkle's helpers and Sparkle, the extension, the app.
            ("codesign", "sign", freetype),
            ("codesign", "sign", libpng),
            *(("codesign", "sign", f"{sparkle}/{helper}") for helper in package.bundle_contract.SPARKLE_HELPERS),
            ("codesign", "sign", sparkle),
            ("codesign", "sign with WallpaperExtension.entitlements", EXTENSION),
            ("codesign", "sign with WallpaperMachine.entitlements", APP),
            ("codesign", "verify --deep --strict", APP),
            ("bundle_contract", "verify_bundle", APP),
            # The image is built and proven, and only then described and hashed.
            ("dmg", "build", IMAGE),
            ("dmg", "verify", IMAGE),
            ("bundle_contract", "verify_bundle", APP),
            ("disk", "write", f"{IMAGE}.metadata.json"),
            ("disk", "write", f"{IMAGE}.sha256"),
        ])
        self.assertEqual(set(self.tools.signed.values()), {Signature("-", hardened_runtime=False, secure_timestamp=False)})

    def test_every_executable_and_library_ends_up_loading_from_the_bundle(self):
        self.package()
        files = (self.binary, self.extension_binary, *sorted((self.app / FRAMEWORKS).glob("*.dylib")))
        self.assertEqual({file.name: tuple(read_commands(file)[key] for key in ("id", "loads", "rpaths")) for file in files}, {
            "WallpaperMachine": ("", ["@rpath/libfreetype.6.dylib", "@rpath/Sparkle.framework/Versions/B/Sparkle",
                                      "@rpath/libswiftCore.dylib", SYSTEM], ["/usr/lib/swift", "@executable_path/../Frameworks"]),
            "WallpaperMachineExtension": ("", ["@rpath/libpng16.16.dylib", SYSTEM], ["@executable_path/../../../../Frameworks"]),
            "libfreetype.6.dylib": ("@rpath/libfreetype.6.dylib", ["@rpath/libpng16.16.dylib", SYSTEM], ["@executable_path/../Frameworks"]),
            "libpng16.16.dylib": ("@rpath/libpng16.16.dylib", [SYSTEM], ["@executable_path/../Frameworks"]),
        })

    def test_the_bundle_carries_the_license_of_every_keg_it_embeds_and_the_generated_notices(self):
        self.package()
        resources = self.app / "Contents/Resources"
        self.assertEqual({file.parent.name: file.read_text() for file in (resources / "Licenses").glob("*/LICENSE")},
                         {"freetype-2.14.1": "freetype license\n", "libpng-1.6.50": "libpng license\n"})
        self.assertEqual((resources / "THIRD-PARTY-NOTICES.txt").read_text(), noticeset().text)

    def test_a_notarized_release_staples_the_app_before_the_image_is_made_and_the_image_before_it_is_proven(self):
        self.package(**RELEASE)
        steps, release = self.tools.steps, Signature("Developer ID Application", hardened_runtime=True, secure_timestamp=True)
        self.assertEqual(steps[steps.index(("codesign", "verify --deep --strict", APP)) + 1:], [
            ("bundle_contract", "verify_bundle", APP),
            ("notary", "notarize", APP),
            ("dmg", "build", IMAGE),
            ("codesign", "sign", IMAGE),
            ("notary", "notarize", IMAGE),
            ("dmg", "verify", IMAGE),
            ("notary", "check_stapled", APP),
            ("bundle_contract", "verify_bundle", APP),
            ("disk", "write", f"{IMAGE}.metadata.json"),
            ("disk", "write", f"{IMAGE}.sha256"),
        ])
        self.assertEqual(self.tools.signed.pop(IMAGE), release._replace(hardened_runtime=False))
        self.assertEqual(set(self.tools.signed.values()), {release})

    def test_the_checksum_is_of_the_stapled_image_and_sits_beside_it_with_the_metadata_and_the_update_archive(self):
        self.package(**RELEASE, sparkle_archive=True)
        products = self.app.parent
        digest = hashlib.sha256((products / IMAGE).read_bytes()).hexdigest()
        self.assertEqual(sorted(path.name for path in products.iterdir()),
                         [IMAGE, f"{IMAGE}.metadata.json", f"{IMAGE}.sha256", IMAGE.removesuffix(".dmg") + ".zip", APP])
        self.assertEqual((products / f"{IMAGE}.sha256").read_text(), f"{digest}  {IMAGE}\n")
        self.assertEqual(json.loads((products / f"{IMAGE}.metadata.json").read_text()),
                         {"version": VERSION, "image": IMAGE, "size": (products / IMAGE).stat().st_size, "sha256": digest})

    def test_a_refusal_that_needs_no_bundle_is_made_before_the_bundle_is_looked_up(self):
        self.tools.answers["security"] = lambda *_: RENEWED
        # What each refusal names, and the arguments that draw it; the second would be refused for its archive too.
        refused = {"2 identities": {**RELEASE, "sparkle_archive": True},
                   "'Apple Development'": {**RELEASE, "sparkle_archive": True, "sign_identity": "Apple Development"},
                   "--sparkle-archive": {"sparkle_archive": True}}
        for named, options in refused.items():
            with self.subTest(named):
                with self.assertRaises(package.PackagingError) as refusal:
                    self.package(**options)
                self.assertIn(named, str(refusal.exception))
        self.assertEqual({tool for tool, _ in self.tools.asked}, {"security"})

    def test_every_refusal_about_the_bundle_comes_before_any_change_and_in_this_order(self):
        tools, frameworks = self.tools, self.app / FRAMEWORKS
        aside, stale, helper = self.binary.with_name("aside"), frameworks / "libold.1.dylib", frameworks / "Sparkle.framework/Versions/B/Autoupdate"
        keg_license, notice = self.libpng.resolve().parents[1] / "LICENSE", self.app / "Contents/Resources/LICENSE"
        bundled, loads, theirs = notice.read_bytes(), read_commands(self.freetype)["loads"], read_commands(self.extension_binary)["loads"]
        # What is wrong, by what the refusal names: how it is made wrong, and how it is put right again.
        wrong = {
            "scripts/build.py": (lambda: self.binary.rename(aside), lambda: aside.rename(self.binary)),
            "libold.1.dylib": (stale.touch, stale.unlink),
            "@rpath/libgone.1.dylib": (lambda: edit_commands(self.extension_binary, loads=[*theirs, "@rpath/libgone.1.dylib"]),
                                       lambda: edit_commands(self.extension_binary, loads=theirs)),
            "Versions/B/Autoupdate": (helper.unlink, helper.touch),
            "Cellar/libpng/1.6.50": (keg_license.unlink, keg_license.touch),
            "mediaremote-adapter/LICENSE": (lambda: notice.write_bytes(b"edited"), lambda: notice.write_bytes(bundled)),
            "cargo tree failed": (lambda: tools.failing.update(notices=check_licenses.ToolError("cargo tree failed")),
                                  lambda: tools.failing.pop("notices")),
            "libfreetype.6.dylib: /usr/lib/libhvf.dylib": (lambda: edit_commands(self.freetype, loads=[*loads, "/usr/lib/libhvf.dylib"]),
                                                           lambda: edit_commands(self.freetype, loads=loads)),
            "libfreetype.6.dylib (26.0)": (lambda: edit_commands(self.freetype, minos="26.0"), lambda: edit_commands(self.freetype, minos="15.0")),
            "background.png": (lambda: tools.failing.update({"image inputs": package.dmg.DiskImageError("background.png is missing")}),
                               lambda: tools.failing.pop("image inputs")),
        }
        for spoil, _ in wrong.values():
            spoil()
        # Everything is wrong at once, so each run shows which check comes first; that one is then put right.
        for named, (_, repair) in wrong.items():
            before = tools.disk()
            with self.subTest(named):
                with self.assertRaises((package.PackagingError, package.dmg.DiskImageError)) as refusal:
                    self.package(require_deployment_target=True)
                self.assertIn(named, str(refusal.exception))
                self.assertEqual((tools.steps, tools.disk()), ([], before))
            repair()
        self.assertEqual(self.package(check=True, require_deployment_target=True)[-1],
                         f"{MARK.ok} Preflight passed; bundle left unchanged: {self.app}")

    def test_a_bundle_that_was_packaged_before_is_refused_before_its_load_commands_are_read(self):
        (self.app / FRAMEWORKS / "libold.1.dylib").touch()
        with self.assertRaises(package.PackagingError):
            self.package()
        self.assertNotIn("otool", [tool for tool, _ in self.tools.asked])

    def test_a_release_whose_build_embedded_no_updater_is_refused_before_any_change(self):
        self.embed_nothing()
        before = self.tools.disk()
        with self.assertRaises(package.PackagingError) as refusal:
            self.package(**RELEASE, sparkle_archive=True)
        self.assertIn("Sparkle.framework", str(refusal.exception))
        self.assertEqual((self.tools.steps, self.tools.disk()), ([], before))

    def test_a_library_still_loaded_from_homebrew_is_found_after_the_contract_check_and_before_notarization(self):
        self.tools.effects["install_name_tool"] = lambda arguments, file: None  # a tool that rewrites nothing
        with self.assertRaises(package.PackagingError):
            self.package(**RELEASE)
        self.assertEqual(self.tools.steps[-1], ("bundle_contract", "verify_bundle", APP))
        self.assertEqual({"notary", "dmg"} & {tool for tool, _, _ in self.tools.steps}, set())

    def test_a_library_built_for_a_newer_macos_raises_the_minimum_once_between_the_licenses_and_the_signatures(self):
        edit_commands(self.freetype, minos="26.0")
        self.package()
        steps, raised = self.tools.steps, ("PlistBuddy", "Set :LSMinimumSystemVersion 26.0", "Contents/Info.plist")
        self.assertEqual(steps.count(raised), 1)
        before, after = steps[:steps.index(raised)], steps[steps.index(raised) + 1:]
        self.assertIn(("disk", "write", "Contents/Resources/THIRD-PARTY-NOTICES.txt"), before)
        self.assertNotIn("codesign", [tool for tool, _, _ in before])
        self.assertEqual(after[0][:2], ("codesign", "sign"))

    def test_a_warning_from_both_contract_checks_is_printed_once(self):
        self.tools.warnings = [["extension adds get-task-allow"], ["extension adds get-task-allow", "image lost a key"]]
        lines = self.package()
        self.assertEqual([line for line in lines if line.startswith(MARK.warn)],
                         [f"{MARK.warn} extension adds get-task-allow", f"{MARK.warn} image lost a key"])

    def test_install_copies_the_packaged_app_to_applications_in_the_home_folder(self):
        self.package(install=True)
        self.assertEqual(tree(self.home / "Applications" / APP), tree(self.app))

    def test_an_installation_that_exists_is_kept_and_refused_only_after_the_checksum_is_written(self):
        installed = self.home / "Applications" / APP
        (installed / "Contents").mkdir(parents=True)
        with self.assertRaises(package.PackagingError):
            self.package(install=True)
        self.assertEqual(tree(installed), {"Contents": None})
        self.assertEqual(self.tools.steps[-1], ("disk", "write", f"{IMAGE}.sha256"))


if __name__ == "__main__":
    unittest.main()
