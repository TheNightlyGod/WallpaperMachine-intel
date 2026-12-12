#!/usr/bin/env python3
"""Unit tests for scripts/lib/macho.py: what a Mach-O file loads, its rpaths, and what is Apple's, read from otool listings."""
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from lib import macho  # noqa: E402

FILE = Path("/products/WallpaperMachine.app/Contents/Frameworks/libfreetype.6.dylib")
# What `otool -l` prints for a library load command and three LC_RPATH entries, one of them twice.
LOAD_COMMANDS = f"""{FILE}:
Load command 12
          cmd LC_LOAD_DYLIB
      cmdsize 56
         name /usr/lib/libSystem.B.dylib (offset 24)
   time stamp 2 Thu Jan  1 08:00:02 1970
      current version 1351.0.0
compatibility version 1.0.0
Load command 13
          cmd LC_RPATH
      cmdsize 32
         path /usr/lib/swift (offset 12)
Load command 14
          cmd LC_RPATH
      cmdsize 48
         path /Users/me/My Builds (arm64)/lib (offset 12)
Load command 15
          cmd LC_RPATH
      cmdsize 32
         path /usr/lib/swift (offset 12)
"""


def loads(*lines):
    """`otool -L` output for FILE: its header, then one load command per line."""
    return "\n".join([f"{FILE}:", *(f"\t{line}" for line in lines)]) + "\n"


class LoadCommandTests(unittest.TestCase):
    def test_otool_unions_load_commands_across_architectures_without_treating_headers_as_dependencies(self):
        listing = """Example.framework/Example (architecture x86_64):
	@rpath/Example.framework/Example (compatibility version 1.0.0, current version 2.0.0)
	/usr/lib/libone.dylib (compatibility version 1.0.0, current version 2.0.0)
Example.framework/Example (architecture arm64):
	@rpath/Example.framework/Example (compatibility version 1.0.0, current version 2.0.0)
	/usr/lib/libtwo.dylib (compatibility version 1.0.0, current version 2.0.0, weak)
"""
        self.assertEqual(macho.parse_otool(listing), [
            "@rpath/Example.framework/Example", "/usr/lib/libone.dylib", "/usr/lib/libtwo.dylib"])
        self.assertEqual(macho.parse_otool(listing, strong_only=True), [
            "@rpath/Example.framework/Example", "/usr/lib/libone.dylib"])

    def test_a_path_with_blanks_and_parentheses_is_one_load_command(self):
        listing = loads("/opt/My App (beta)/libone.dylib (compatibility version 1.0.0, current version 2.0.0)")
        self.assertEqual(macho.parse_otool(listing), ["/opt/My App (beta)/libone.dylib"])

    def test_only_a_weak_load_is_left_out_of_the_unconditional_ones(self):
        listing = loads("/usr/lib/libweak.dylib (compatibility version 1.0.0, current version 1.0.0, weak)  ",
                        "/usr/lib/libreexport.dylib (compatibility version 1.0.0, current version 1.0.0, reexport)",
                        "/usr/lib/libupward.dylib (compatibility version 1.0.0, current version 1.0.0, upward)")
        self.assertEqual(macho.parse_otool(listing),
                         ["/usr/lib/libweak.dylib", "/usr/lib/libreexport.dylib", "/usr/lib/libupward.dylib"])
        self.assertEqual(macho.parse_otool(listing, strong_only=True),
                         ["/usr/lib/libreexport.dylib", "/usr/lib/libupward.dylib"])

    def test_a_library_weak_in_one_architecture_and_not_in_another_is_loaded_unconditionally(self):
        listing = (f"{FILE} (architecture x86_64):\n"
                   "\t/usr/lib/libone.dylib (compatibility version 1.0.0, current version 1.0.0, weak)\n"
                   "\t/usr/lib/libtwo.dylib (compatibility version 1.0.0, current version 1.0.0)\n"
                   f"{FILE} (architecture arm64):\n"
                   "\t/usr/lib/libone.dylib (compatibility version 1.0.0, current version 1.0.0)\n")
        self.assertEqual(macho.parse_otool(listing), ["/usr/lib/libone.dylib", "/usr/lib/libtwo.dylib"])
        self.assertEqual(macho.parse_otool(listing, strong_only=True), ["/usr/lib/libtwo.dylib", "/usr/lib/libone.dylib"])

    def test_a_listing_of_headers_alone_has_no_load_commands(self):
        for listing in ("", f"{FILE}:\n", f"{FILE} (architecture arm64):\n"):
            with self.subTest(listing=listing):
                self.assertEqual(macho.parse_otool(listing), [])


class RpathTests(unittest.TestCase):
    def test_every_lc_rpath_entry_in_load_command_order_and_nothing_else(self):
        self.assertEqual(macho.parse_rpaths(LOAD_COMMANDS), ["/usr/lib/swift", "/Users/me/My Builds (arm64)/lib", "/usr/lib/swift"])

    def test_a_file_without_lc_rpath_has_none(self):
        self.assertEqual(macho.parse_rpaths(f"{FILE}:\nLoad command 0\n      cmd LC_SEGMENT_64\n  cmdsize 72\n  segname __PAGEZERO\n"), [])


class SystemDependencyTests(unittest.TestCase):
    def test_apple_s_own_paths_and_the_swift_runtime_through_rpath_belong_to_the_system(self):
        for dependency, system in (
            ("/usr/lib/libSystem.B.dylib", True),
            ("/usr/lib/swift/libswiftCore.dylib", True),
            ("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", True),
            ("/Library/Apple/usr/lib/libexample.dylib", True),
            ("@rpath/libswiftCore.dylib", True),
            ("@rpath/libswift_Concurrency.dylib", True),
            ("/usr/local/lib/libpng16.16.dylib", False),
            ("/usr/libexec/example", False),
            ("/Library/Frameworks/Sparkle.framework/Sparkle", False),
            ("/opt/homebrew/lib/libpng16.16.dylib", False),
            ("@rpath/libpng16.16.dylib", False),
            ("@rpath/Sparkle.framework/Versions/B/Sparkle", False),
            ("@executable_path/../Frameworks/libswiftCore.dylib", False),
            ("@loader_path/libswiftCore.dylib", False),
        ):
            with self.subTest(dependency=dependency):
                self.assertEqual(macho.is_system(dependency), system)


if __name__ == "__main__":
    unittest.main()
