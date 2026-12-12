"""What a Mach-O file loads, read from `otool` listings; shared by packaging and the license check."""

SYSTEM_PREFIXES = ("/usr/lib/", "/System/", "/Library/Apple/")


def parse_otool(text, *, strong_only=False):
    """The unique load commands from every architecture in an `otool -L` listing."""
    return list(dict.fromkeys(line.strip().split(" (compatibility version ", 1)[0] for line in text.splitlines()
                              if " (compatibility version " in line and not (strong_only and line.rstrip().endswith(", weak)"))))


def parse_rpaths(text):
    """The LC_RPATH entries in an `otool -l` listing, in load-command order."""
    load_commands = text.splitlines()
    return [load_commands[index + 2].strip().split(" (offset")[0].removeprefix("path ")
            for index, line in enumerate(load_commands) if line.strip() == "cmd LC_RPATH"]


def is_system(dependency):
    # Swift's runtime libraries are loaded from the OS through @rpath, as package.py also assumes.
    return dependency.startswith(SYSTEM_PREFIXES) or dependency.startswith("@rpath/libswift")
