"""The parts of `scripts/release_notes.py`, split by what each one talks to.

A part lives in the module of its collaborator: git, the release-notes model, GitHub's REST
API, the CHANGELOG.md format the app parses, or nothing at all. The script joins them into
the notes and runs the commands.
"""
