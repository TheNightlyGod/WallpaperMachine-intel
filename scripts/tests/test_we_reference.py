#!/usr/bin/env python3
"""Unit tests for the capture queue, Workshop fetch and unpack, scene clock, web page jobs and image handling in scripts/we_reference.py."""
from __future__ import annotations

from http.server import ThreadingHTTPServer
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
import urllib.error
import urllib.request

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
SPEC = importlib.util.spec_from_file_location("we_reference", SCRIPTS / "we_reference.py")
we_reference = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(we_reference)


def wallpaper(root: Path, name: str) -> Path:
    folder = root / name
    (folder / "materials").mkdir(parents=True)
    (folder / "project.json").write_text('{"type": "scene"}')
    (folder / "materials/a b.json").write_text("{}")
    (folder / ".DS_Store").write_text("x")
    (folder / "config.toml").write_text("x")
    return folder


class CaptureServerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        (root / "secret.txt").write_text("outside")
        self.shots = root / "shots"
        self.run = we_reference.CaptureRun([wallpaper(root, "111"), wallpaper(root, "222")], self.shots, delays=(8, 7))
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), we_reference.handler(self.run, "http://vm-host", root / "log"))
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.httpd.server_address[1]}"

    def tearDown(self):
        self.httpd.shutdown()
        self.httpd.server_close()
        self.temp.cleanup()

    def request(self, path, data=None, method="GET"):
        try:
            with urllib.request.urlopen(urllib.request.Request(self.base + path, data=data, method=method)) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as error:
            return error.code, b""

    def test_the_worker_is_handed_each_wallpaper_once_and_told_when_the_queue_is_empty(self):
        status, script = self.request("/worker.ps1")
        self.assertEqual(status, 200)
        self.assertIn(b"'http://vm-host'", script)
        self.assertIn(b"Wallpaper Engine has crashed", script)
        self.assertIn(b"WeReferenceCrashCheck", script)
        first = json.loads(self.request("/next")[1])
        self.assertEqual(first["id"], "111")
        self.assertEqual(first["shots"], [8, 7])
        self.assertEqual(first["files"], [{"path": "materials/a b.json", "size": 2}, {"path": "project.json", "size": 17}])
        self.assertEqual(json.loads(self.request("/next")[1])["id"], "222")
        self.assertEqual(json.loads(self.request("/next")[1]), {"done": True})
        self.assertTrue(self.run.drained.is_set())

    def test_the_poller_installer_points_the_vm_at_this_server(self):
        status, script = self.request("/install-poller.ps1")
        self.assertEqual(status, 200)
        self.assertIn(b"'http://vm-host'", script)
        self.assertNotIn(b"__SERVER__", script)

    def test_only_files_inside_a_queued_wallpaper_are_served(self):
        self.assertEqual(self.request("/file/111/materials/a%20b.json"), (200, b"{}"))
        self.assertEqual(self.request("/file/111/..%2Fsecret.txt")[0], 404)
        self.assertEqual(self.request("/file/111/../secret.txt")[0], 404)
        self.assertEqual(self.request("/file/333/project.json")[0], 404)

    def test_shots_and_screen_geometry_are_recorded_until_every_wallpaper_is_settled(self):
        self.assertEqual(self.request("/shot/111/1?opened=1000&taken=16000", b"png1", "PUT")[0], 200)
        self.assertEqual(self.request("/shot/111/0?opened=1000&taken=9000", b"png0", "PUT")[0], 200)
        self.assertEqual(self.request("/shot/333/0", b"png", "PUT")[0], 403)
        self.assertFalse(self.run.wait(0))
        self.request("/done/111", json.dumps({"screen": [3456, 2024], "work": [0, 0, 3456, 1928]}).encode(), "POST")
        self.request("/fail/222", b"download failed", "POST")
        self.assertTrue(self.run.wait(0))
        self.assertEqual((self.shots / "111-0.png").read_bytes(), b"png0")
        meta = json.loads((self.shots / "111.json").read_text())
        self.assertEqual(we_reference.scene_times(meta), [8.0, 15.0])
        self.assertEqual(meta["work"], [0, 0, 3456, 1928])
        self.assertEqual(self.run.failed, {"222": "download failed"})

    def test_a_worker_without_wallpaper_engine_ends_the_run(self):
        self.request("/abort", b"wallpaper64.exe not found", "POST")
        self.assertTrue(self.run.wait(0))
        self.assertEqual(self.run.aborted, "wallpaper64.exe not found")


FAKE_STEAMCMD = """#!/bin/sh
echo "$@" > "$HOME/../args"
while [ $# -gt 0 ]; do
  case "$1" in
    +force_install_dir) dir="$2";;
    +workshop_download_item) item="$3";;
  esac
  shift
done
%s
"""


class FetchTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        self.home, self.into = root / "home", root / "artifacts/issue-1"
        (self.home / "SteamCMD/MacOS").mkdir(parents=True)
        (self.home / "SteamSession/Library/Application Support/Steam").mkdir(parents=True)
        (self.home / "SteamSession/account").write_text("someone\n")

    def tearDown(self):
        self.temp.cleanup()

    def steamcmd(self, body):
        tool = self.home / "SteamCMD/MacOS/steamcmd"
        tool.write_text(FAKE_STEAMCMD % body)
        tool.chmod(0o755)

    @unittest.skipUnless(sys.platform == "darwin", "fetch clears quarantine with xattr")
    def test_an_item_is_downloaded_with_the_saved_sign_in_and_no_copy_of_it_is_left(self):
        self.steamcmd('mkdir -p "$dir/steamapps/workshop/content/431960/$item" && '
                      'echo {} > "$dir/steamapps/workshop/content/431960/$item/project.json"')
        folder = we_reference.fetch_item("111", self.into, app_home=self.home)
        self.assertEqual(folder, self.into / "111")
        self.assertTrue((folder / "project.json").is_file())
        self.assertEqual(sorted(p.name for p in self.into.iterdir()), ["111", "args"])
        self.assertIn("+login someone +workshop_download_item 431960 111", (self.into / "args").read_text())

    @unittest.skipUnless(sys.platform == "darwin", "fetch clears quarantine with xattr")
    def test_a_folder_named_relative_to_the_working_directory_receives_the_item(self):
        self.steamcmd('mkdir -p "$dir/steamapps/workshop/content/431960/$item" && '
                      'echo {} > "$dir/steamapps/workshop/content/431960/$item/project.json"')
        here = os.getcwd()
        os.chdir(self.temp.name)
        try:
            we_reference.fetch_item("111", Path("artifacts/issue-1"), app_home=self.home)
        finally:
            os.chdir(here)
        self.assertTrue((self.into / "111/project.json").is_file())
        self.assertEqual(sorted(p.name for p in self.into.iterdir()), ["111", "args"])

    @unittest.skipUnless(sys.platform == "darwin", "fetch clears quarantine with xattr")
    def test_an_expired_sign_in_is_reported_and_never_answered(self):
        self.steamcmd('printf "Cached credentials not found.\\npassword: "; exit 5')
        with self.assertRaisesRegex(RuntimeError, "signs in again"):
            we_reference.fetch_item("111", self.into, app_home=self.home)
        self.assertEqual([p.name for p in self.into.iterdir()], ["args"])

    @unittest.skipUnless(sys.platform == "darwin", "fetch clears quarantine with xattr")
    def test_access_denied_is_reported_at_the_right_stage_without_terminal_output(self):
        cached = "echo 'Logging in using cached credentials'"
        denied = "echo 'Logging in user someone to Steam Public...ERROR (Access Denied)' >&2"
        cases = [
            ([cached, denied], "signs in again"),
            ([denied], "download"),
            ([cached, "echo 'Waiting for user info...OK'", "echo 'Download item failed (Access Denied)'"], "download"),
        ]
        for lines, expected in cases:
            with self.subTest(lines=lines):
                self.steamcmd("\n".join([*lines, "echo 'Unloading Steam API for someone'", "exit 5"]))
                with self.assertRaises(RuntimeError) as failure:
                    we_reference.fetch_item("111", self.into, app_home=self.home)
                self.assertIn(expected, str(failure.exception))
                self.assertNotIn("someone", str(failure.exception))

    def test_without_a_saved_sign_in_nothing_runs(self):
        (self.home / "SteamSession/account").unlink()
        with self.assertRaises(SystemExit):
            we_reference.fetch_item("111", self.into, app_home=self.home)
        self.assertFalse(self.into.exists())

    def test_fetch_sign_in_classifier_handles_cached_refusals_on_any_platform(self):
        self.assertTrue(we_reference.fetch_needs_sign_in(
            "Logging in using cached credentials\n"
            "Logging in user someone to Steam Public...ERROR (Access Denied)\n"
            "Unloading Steam API\n"
        ))
        self.assertTrue(we_reference.fetch_needs_sign_in(
            "Logging in using cached credentials\n"
            "FAILED (Invalid cached credentials)\n"
            "Unloading Steam API\n"
        ))
        self.assertFalse(we_reference.fetch_needs_sign_in(
            "Logging in user someone to Steam Public...ERROR (Access Denied)\n"
        ))
        self.assertFalse(we_reference.fetch_needs_sign_in(
            "Logging in using cached credentials\n"
            "Waiting for user info...OK\n"
            "ERROR! Download item 111 failed (Access Denied).\n"
        ))

    def test_check_fetch_result_hides_account_names_for_terminal_cache_refusal(self):
        proc = subprocess.CompletedProcess(
            ["steamcmd"], 5,
            stdout=(
                "Logging in using cached credentials\n"
                "Logging in user secret_user to Steam Public...\n"
                "FAILED (Invalid cached credentials)\n"
            ),
        )
        with self.assertRaises(RuntimeError) as failure:
            we_reference.check_fetch_result(proc, self.into / "missing")
        self.assertIn("signs in again", str(failure.exception))
        self.assertNotIn("secret_user", str(failure.exception))


def package(entries: list[tuple[str, bytes]]) -> bytes:
    def text(value: str) -> bytes:
        raw = value.encode()
        return len(raw).to_bytes(4, "little") + raw
    header, body = text("PKGV0019") + len(entries).to_bytes(4, "little"), b""
    for name, content in entries:
        header += text(name) + len(body).to_bytes(4, "little") + len(content).to_bytes(4, "little")
        body += content
    return header + body


class UnpackTests(unittest.TestCase):
    def test_a_package_is_extracted_entry_by_entry(self):
        with tempfile.TemporaryDirectory() as temp:
            pkg = Path(temp) / "scene.pkg"
            pkg.write_bytes(package([("scene.json", b'{"objects": []}'), ("particles/fire.json", b"{}")]))
            names = we_reference.unpack_pkg(pkg, Path(temp) / "out")
            self.assertEqual(names, ["scene.json", "particles/fire.json"])
            self.assertEqual((Path(temp) / "out/scene.json").read_bytes(), b'{"objects": []}')
            self.assertEqual((Path(temp) / "out/particles/fire.json").read_bytes(), b"{}")

    def test_an_entry_outside_the_folder_is_refused(self):
        with tempfile.TemporaryDirectory() as temp:
            pkg = Path(temp) / "scene.pkg"
            pkg.write_bytes(package([("../escaped.json", b"{}")]))
            with self.assertRaises(SystemExit):
                we_reference.unpack_pkg(pkg, Path(temp) / "out")
            self.assertFalse((Path(temp) / "escaped.json").exists())


class MainCheckoutTests(unittest.TestCase):
    def test_a_worktree_shares_the_frames_of_the_checkout_it_was_made_from(self):
        from lib.paths import main_checkout

        with tempfile.TemporaryDirectory() as directory:
            main, linked = Path(directory, "main").resolve(), Path(directory, "linked").resolve()
            git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", str(main)]
            main.mkdir()
            subprocess.run(git + ["init", "-q"], check=True)
            subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", "start"], check=True)
            subprocess.run(git + ["worktree", "add", "-q", "--detach", str(linked)], check=True)
            self.assertEqual(main_checkout(main), main)
            self.assertEqual(main_checkout(linked), main)
            self.assertEqual(main_checkout(Path(directory)), Path(directory))


class CaptureDelayTests(unittest.TestCase):
    def jobs_for(self, argv):
        """The shot delays the worker is handed when capture runs with argv."""
        handed = []
        class Stop(Exception):
            pass
        def fake_run(folders, shots, delays):
            handed.append(list(delays))
            raise Stop
        with tempfile.TemporaryDirectory() as root:
            folder = wallpaper(Path(root), "333")
            with mock.patch.object(we_reference, "CaptureRun", fake_run), self.assertRaises(Stop):
                we_reference.main(["--shots", root, "capture", *argv, str(folder)])
        return handed[0]

    def test_the_first_shot_waits_long_enough_for_a_heavy_scene_to_appear(self):
        first, second = self.jobs_for([])
        self.assertGreaterEqual(first, 30)
        self.assertGreater(second, 0)

    def test_the_delays_can_be_set_for_one_capture(self):
        self.assertEqual(self.jobs_for(["--delays", "40", "20"]), [40.0, 20.0])


class SceneClockTests(unittest.TestCase):
    def test_a_capture_without_times_uses_the_workers_shot_delays(self):
        self.assertEqual(we_reference.scene_times({}), [8.0, 15.0])

    def test_the_render_clock_reads_the_time_of_day_wallpaper_engine_opened_the_wallpaper(self):
        now = 1_800_000_000
        saved = os.environ.get("TZ")
        try:
            for gmtoff in (8 * 3600, -5 * 3600, 0):
                for opened in (now, now - 3600 - 17, now - 3 * 86400 + 600):
                    with self.subTest(gmtoff=gmtoff, opened=opened):
                        os.environ["TZ"] = we_reference.reference_tz(opened * 1000, now, gmtoff)
                        time.tzset()
                        expected = time.gmtime(opened + gmtoff)
                        self.assertEqual(time.localtime(now)[3:6], expected[3:6])
        finally:
            if saved is None:
                os.environ.pop("TZ", None)
            else:
                os.environ["TZ"] = saved
            time.tzset()


class WebRenderTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.folder = self.root / "444"
        self.folder.mkdir()
        self.project = {"type": "web", "file": "page.html", "general": {"properties": {
            "speed": {"type": "slider", "value": 2.5, "text": "Speed", "min": 0, "max": 5},
            "mode": {"type": "combo", "value": 3, "options": [{"label": "a", "value": 3}]},
            "title": {"type": "text", "value": "日本語"},
            "header": {"type": "group"},
        }}}
        (self.folder / "project.json").write_text(json.dumps(self.project), encoding="utf-8")
        (self.root / "shots").mkdir()
        (self.root / "shots/444.json").write_text(json.dumps(
            {"opened": 1_000_000, "taken": [1_030_000, 1_045_500], "screen": [3456, 2024]}))

    def tearDown(self):
        self.temp.cleanup()

    def test_the_page_is_given_its_own_values_as_the_host_first_delivers_them(self):
        payload = json.loads(we_reference.web_properties(self.project))
        self.assertEqual(payload, {
            "speed": {"value": 2.5, "type": "slider"},
            "mode": {"value": 3, "type": "combo"},
            "title": {"value": "日本語", "type": "text"},
        })

    def test_a_job_shoots_the_page_at_the_screenshots_size_and_moments(self):
        meta = we_reference.shot_meta(self.root / "shots", "444")
        job = we_reference.web_job(self.folder, self.project, meta, self.root / "out")
        self.assertEqual(job["entry"], "page.html")
        self.assertEqual(job["pixels"], [3456, 2024])
        self.assertEqual([shot["at"] for shot in job["shots"]], [30.0, 45.5])
        self.assertEqual([Path(shot["out"]).name for shot in job["shots"]], ["444-0.png", "444-1.png"])

    def test_web_pages_are_drawn_by_the_app_page_host_and_need_no_scene_binary(self):
        calls = []
        def fake_run(command, env=None, **kwargs):
            calls.append((command, env))
            jobs = json.loads(Path(env["WALLPAPER_MACHINE_WEB_REFERENCE"]).read_text())["jobs"]
            for job in jobs:
                for shot in job["shots"]:
                    Path(shot["out"]).write_bytes(b"png")
            return subprocess.CompletedProcess(command, 0)
        with mock.patch.object(we_reference.subprocess, "run", fake_run):
            status = we_reference.main(["--shots", str(self.root / "shots"), "--out", str(self.root / "out"),
                                        "render", str(self.folder), "--binary", str(self.root / "missing")])
        self.assertEqual(status, 0)
        self.assertEqual(len(calls), 1)
        command, env = calls[0]
        self.assertIn("WebWallpaperReferenceRenderTests", command)
        self.assertEqual(Path(command[1]).name, "test.py")


class ImageTests(unittest.TestCase):
    def test_a_bmp_round_trips_rows_whose_width_needs_padding(self):
        rgb = bytes(range(5 * 3 * 3))
        self.assertEqual(we_reference.read_bmp(we_reference.bmp(5, 3, rgb)), (5, 3, rgb))

    @unittest.skipUnless(sys.platform == "darwin", "frames are converted with sips")
    def test_the_work_area_leaves_the_taskbar_out(self):
        width, height = 64, 48
        # Grey wallpaper over the top 36 rows, a red taskbar under it.
        rgb = bytes([90, 90, 90] * width * 36 + [255, 0, 0] * width * 12)
        with tempfile.TemporaryDirectory() as directory:
            raw, png = Path(directory) / "frame.bmp", Path(directory) / "frame.png"
            raw.write_bytes(we_reference.bmp(width, height, rgb))
            subprocess.run(["sips", "-s", "format", "png", str(raw), "--out", str(png)], check=True, capture_output=True)
            area = we_reference.load(png, [width, height], [0, 0, width, 36], 16, 12)
        self.assertEqual(len(area), 16 * 12 * 3)
        # Resampling may blend the taskbar into the last row; every row above it is wallpaper.
        above = area[:16 * 11 * 3]
        self.assertTrue(all(abs(a - b) <= 8 for a, b in zip(above, [90, 90, 90] * 16 * 11)))

    def test_identical_pictures_measure_no_difference(self):
        picture = bytes([10, 200, 30, 40, 50, 60] * 8)
        result = we_reference.metrics(picture, picture)
        self.assertEqual((result["mean_abs"], result["off48"], result["corr"]), (0.0, 0.0, 1.0))


if __name__ == "__main__":
    unittest.main()
