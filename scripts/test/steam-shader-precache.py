#!/usr/bin/env python3
"""Host-side checks of steam-shader-precache: what it replays, when it stops and what it remembers."""
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import struct
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import zlib

# Loading the hook must not leave a __pycache__ in guest/layer (it would ship in the layer).
sys.dont_write_bytecode = True

path = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac/steam-shader-precache"
loader = importlib.machinery.SourceFileLoader("steam_shader_precache", str(path))
spec = importlib.util.spec_from_loader(loader.name, loader)
precache = importlib.util.module_from_spec(spec)
loader.exec_module(precache)

# Fossilize's resource tags
APPLICATION_INFO, GRAPHICS_PIPELINE, APPLICATION_LINK = 0, 6, 8

MANIFEST = """"AppState"
{
	"installdir"		"%s"
	"InstalledDepots"
	{
		"%d"
		{
			"manifest"		"99"
		}
	}
}
"""


def foz_entry(tag, key, content=None):
    """Tag and hash in hex, then size, format (2: deflate), CRC and size uncompressed, then the content."""
    data = json.dumps(content).encode() if content else b""
    packed = zlib.compress(data)
    return f"{tag:024x}{key:016x}".encode() + struct.pack("<4I", len(packed), 2, 0, len(data)) + packed


class PrecacheTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.steam = root / "Steam"
        self.proc = root / "proc"
        self.cgroup = root / "cgroup"
        self.apps = root / "cgroup/user.slice/user-1000.slice/user@1000.service/app.slice"
        self.apps.mkdir(parents=True)
        self.calls = root / "calls"
        self.runtime = root / "runtime"
        self.runtime.mkdir()
        self.pressure = self.runtime / "steamac-memory-pressure"
        self.replayer = root / "fossilize-replay"
        # A graceful stop may clear the condition before the caller reaps the child.
        self.replayer.write_text(
            '#!/bin/sh\ntrap \'if [ -n "$FAKE_TRIGGER" ]; then rm -f "$FAKE_TRIGGER"; fi; exit 0\' TERM\n'
            'echo "$@" >> "%s"\n'
            'if [ -n "$FAKE_TRIGGER" ]; then printf "%%s" "$FAKE_TRIGGER_VALUE" > "$FAKE_TRIGGER"; sleep 2; fi\n'
            'exit "$FAKE_EXIT"\n' % self.calls)
        self.replayer.chmod(0o755)
        self.env = patch.dict(os.environ, {
            "STEAMAC_PROC_ROOT": str(self.proc),
            "STEAMAC_STEAM_ROOT": str(self.steam), "STEAMAC_GFX_STATE": str(root / "state"),
            "STEAMAC_CGROUP_ROOT": str(self.cgroup), "STEAMAC_REPLAYER": str(self.replayer),
            "XDG_RUNTIME_DIR": str(self.runtime), "FAKE_TRIGGER": "", "FAKE_EXIT": "0"})
        self.env.start()

    def tearDown(self):
        precache._stop_requested = False
        precache._wake_pipe = None
        self.env.stop()
        self.tmp.cleanup()

    def foz(self, appid, rel, data=b"x"):
        p = self.steam / "steamapps/shadercache" / appid / "fozpipelinesv6" / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p

    def scope(self, appid, procs="123\n"):
        d = self.apps / f"app-steam-app{appid}-4242.scope"
        d.mkdir(exist_ok=True)
        (d / "cgroup.procs").write_text(procs)
        return d

    def replayed(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_replays_swarm_bucket_and_local_archives_but_not_steam_bookkeeping(self):
        bucket = "steamapprun_pipeline_cache.eb3c3503f5dca012"
        keep = [self.foz("2005010", "steam_pipeline_cache.foz"),
                self.foz("2005010", f"{bucket}/steam_pipeline_cache.foz"),
                self.foz("2005010", f"{bucket}/steamapp_pipeline_cache.foz"),
                self.foz("2005010", f"{bucket}/steamapprun_pipeline_cache.db21f0fa1ed10133.1.foz")]
        self.foz("2005010", f"{bucket}/replay_cache.f7b3a89b2429379793aee7648453506a.foz")
        self.foz("2005010", f"{bucket}/steam_pipeline_cache_whitelist.foz")
        self.assertTrue(precache.run_once(precache.load_state()))
        (call,) = self.replayed()
        args = call.split()
        self.assertEqual(sorted(a for a in args if a.endswith(".foz")), sorted(map(str, keep)))

    def test_unchanged_archives_are_not_replayed_again_until_one_changes(self):
        p = self.foz("2005010", "steam_pipeline_cache.foz")
        self.foz("894020", "steam_pipeline_cache.foz")
        state = precache.load_state()
        precache.run_once(state)
        self.assertEqual(len(self.replayed()), 2)
        precache.run_once(precache.load_state())
        self.assertEqual(len(self.replayed()), 2)
        p.write_bytes(b"grown by a download")
        precache.run_once(precache.load_state())
        self.assertEqual(len(self.replayed()), 3)
        self.assertIn("2005010", self.replayed()[-1])

    def test_steam_replay_has_priority(self):
        self.foz("1174180", "steam_pipeline_cache.foz")
        comm = self.proc / "123" / "comm"
        comm.parent.mkdir(parents=True)
        comm.write_text("fossilize_repla\n")
        state = {}
        self.assertFalse(precache.run_once(state))
        self.assertFalse(state)
        self.assertFalse(self.calls.exists())
        self.assertTrue(precache.pause_reason("1174180", True))
        comm.write_text("fossilize-repla\n")
        self.assertTrue(precache.run_once(state))
        self.assertIn("1174180", state)

    def test_steam_scopes_are_not_games(self):
        self.scope(0)
        self.scope(769)
        self.scope(2005010, procs="")
        self.assertEqual(precache.games_running(), set())
        self.scope(2005010)
        self.assertEqual(precache.games_running(), {"2005010"})

    def test_a_driver_update_replays_every_title_again(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.foz("894020", "steam_pipeline_cache.foz")
        self.assertTrue(precache.run_once(precache.load_state(), "aa"))
        self.assertTrue(precache.run_once(precache.load_state(), "aa"))
        self.assertEqual(len(self.replayed()), 2)
        self.assertTrue(precache.run_once(precache.load_state(), "bb"))
        self.assertEqual(len(self.replayed()), 4)
        self.assertTrue(precache.run_once(precache.load_state(), "bb"))
        self.assertEqual(len(self.replayed()), 4)

    def test_what_an_older_version_remembered_is_replayed_once(self):
        p = self.foz("2005010", "steam_pipeline_cache.foz")
        appdir = self.steam / "steamapps/shadercache/2005010"
        st = p.stat()
        state = {"2005010": [[str(p.relative_to(appdir)), st.st_size, st.st_mtime_ns]]}
        self.assertTrue(precache.run_once(state, "aa"))
        self.assertTrue(precache.run_once(state, "aa"))
        self.assertEqual(len(self.replayed()), 1)

    def test_titles_played_last_come_first(self):
        for appid, mtime in [("730", 100), ("2005010", 300), ("894020", 200)]:
            os.utime(self.foz(appid, "steam_pipeline_cache.foz"), (mtime, mtime))
        self.assertTrue(precache.run_once(precache.load_state()))
        order = [next(a for a in ("730", "2005010", "894020") if f"/{a}/" in call) for call in self.replayed()]
        self.assertEqual(order, ["2005010", "894020", "730"])

    def test_a_running_game_gets_its_own_pipelines_and_only_those(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.foz("894020", "steam_pipeline_cache.foz")
        self.scope(2005010)
        self.assertFalse(precache.run_once(precache.load_state()))
        (call,) = self.replayed()
        self.assertIn("/2005010/", call)
        self.assertEqual(list(precache.load_state()), ["2005010"])
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)

    def test_the_replay_of_a_game_that_starts_goes_on_beside_it(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        procs = self.scope(2005010, procs="") / "cgroup.procs"
        with patch.dict(os.environ, FAKE_TRIGGER=str(procs), FAKE_TRIGGER_VALUE="123\n"), \
             patch.object(precache, "POLL_SECONDS", 0.05):
            self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(precache.load_state(), {})
        procs.write_text("123\n")
        with patch.object(precache.os, "cpu_count", return_value=8):
            precache.run_once(precache.load_state())
        self.assertIn("--num-threads 4 ", self.replayed()[-1])
        self.assertIn("2005010", precache.load_state())

    def test_another_game_stops_the_replay_beside_a_game(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.scope(2005010)
        self.interrupt_replay(self.scope(1167630, procs="") / "cgroup.procs", "123\n", finished=False)

    def test_nothing_replays_while_a_game_runs(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.scope(1167630)
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])

    def interrupt_replay(self, trigger, value, finished=True):
        self.foz("2005010", "steam_pipeline_cache.foz")
        with patch.dict(os.environ, FAKE_TRIGGER=str(trigger), FAKE_TRIGGER_VALUE=value), \
             patch.object(precache, "POLL_SECONDS", 0.05):
            self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(precache.load_state(), {})
        self.assertEqual(precache.run_once(precache.load_state()), finished)
        self.assertIn("2005010", precache.load_state())
        self.assertEqual(len(self.replayed()), 2)

    def test_a_game_starting_stops_the_replay_even_if_the_game_exits_during_stop(self):
        self.interrupt_replay(self.scope(1167630, procs="") / "cgroup.procs", "123\n")

    def test_pressure_stops_the_replay_even_if_the_host_releases_it_during_stop(self):
        self.interrupt_replay(self.pressure, str(time.monotonic_ns() + 35_000_000_000))

    def test_active_pressure_blocks_replay_until_normal(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.pressure.write_text(str(time.monotonic_ns() + 35_000_000_000))
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])
        self.assertEqual(precache.load_state(), {})
        self.pressure.unlink()
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_pressure_expires_without_a_normal_message(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        deadline = time.monotonic_ns() + 35_000_000_000
        self.pressure.write_text(str(deadline))
        with patch.object(precache.time, "monotonic_ns", return_value=deadline - 1):
            self.assertFalse(precache.run_once(precache.load_state()))
        with patch.object(precache.time, "monotonic_ns", return_value=deadline):
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_pressure_does_not_carry_to_a_fresh_runtime_directory(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.pressure.write_text(str(time.monotonic_ns() + 35_000_000_000))
        self.assertFalse(precache.run_once(precache.load_state()))
        self.runtime.rename(self.runtime.with_name("old-runtime"))
        self.runtime.mkdir()
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_replay_failure_under_pressure_is_an_interruption(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        # The child dies on its own under pressure, between two looks at it.
        self.replayer.write_text('#!/bin/sh\nprintf "%%s" "$FAKE_TRIGGER_VALUE" > "%s"\nexit 1\n' % self.pressure)
        with patch.dict(os.environ, FAKE_TRIGGER_VALUE=str(time.monotonic_ns() + 35_000_000_000)):
            self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(precache.load_state(), {})

    def test_another_library_and_its_native_title(self):
        library = Path(self.tmp.name) / "Share"
        (self.steam / "steamapps").mkdir(parents=True)
        (self.steam / "steamapps/libraryfolders.vdf").write_text(
            '"libraryfolders" { "0" { "path" "%s" } "1" { "path" "%s" } }' % (self.steam, library))
        steam, self.steam = self.steam, library
        self.archive("362890", {"bms.exe": [1], "bms_linux": [2]})
        self.install("362890", "bms_linux", depot=12)
        self.steam = steam
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed_pipelines(), [2])
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)

    def archive(self, appid, recorded):
        """A Fossilize archive. recorded: the graphics pipelines (numbers) of each program."""
        data = b"\x81FOSSILIZEDB\0\0\0\x06"
        for app, (program, pipelines) in enumerate(recorded.items(), start=1000):
            for pipeline in pipelines:
                data += foz_entry(GRAPHICS_PIPELINE, pipeline)
                if program:
                    data += foz_entry(APPLICATION_LINK, app * 1000 + pipeline, {"link": {
                        "application": f"{app:x}", "tag": GRAPHICS_PIPELINE, "hash": f"{pipeline:x}"}})
            data += foz_entry(APPLICATION_INFO, app, {"applicationInfo": {"applicationName": program}})
        self.foz(appid, "steam_pipeline_cache.foz", data)

    def install(self, appid, program, depot):
        apps = self.steam / "steamapps"
        directory = apps / "common" / f"Game {appid}"
        directory.mkdir(parents=True, exist_ok=True)
        (directory / program).touch()
        (apps / f"appmanifest_{appid}.acf").write_text(MANIFEST % (directory.name, depot))

    def replayed_pipelines(self):
        """The pipelines on the whitelist of the last replay."""
        args = self.replayed()[-1].split()
        with open(args[args.index("--on-disk-replay-whitelist") + 1], "rb") as f:
            return [key for _, key, _ in precache.entries(f)]

    def test_a_native_title_leaves_out_what_only_windows_programs_recorded(self):
        self.archive("362890", {"bms.exe": [1, 2], "Other.EXE": [1], "bms_linux": [2, 3], "": [4]})
        self.install("362890", "bms_linux", depot=12)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed_pipelines(), [2, 3, 4])
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)

    def test_a_native_title_no_windows_program_recorded_is_replayed_whole(self):
        self.archive("362890", {"bms_linux": [2, 3], "": [4]})
        self.install("362890", "bms_linux", depot=12)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertNotIn("whitelist", self.replayed()[-1])
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)

    def test_a_title_with_a_windows_program_is_replayed_whole(self):
        self.archive("362890", {"bms.exe": [1], "bms_linux": [2]})
        self.install("362890", "Bms.EXE", depot=13)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertNotIn("whitelist", self.replayed()[-1])

    def test_a_title_whose_files_cannot_all_be_read_is_replayed_whole(self):
        self.archive("362890", {"bms.exe": [1], "bms_linux": [2]})
        self.install("362890", "bms_linux", depot=12)
        unreadable = self.steam / "steamapps/common/Game 362890/bin"
        unreadable.mkdir(mode=0)
        self.assertTrue(precache.run_once(precache.load_state()))
        unreadable.chmod(0o700)
        self.assertNotIn("whitelist", self.replayed()[-1])

    def test_a_title_without_a_manifest_is_replayed_whole(self):
        self.archive("362890", {"bms.exe": [1], "bms_linux": [2]})
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertNotIn("whitelist", self.replayed()[-1])

    def test_an_archive_that_cannot_be_read_is_replayed_whole(self):
        self.foz("362890", "steam_pipeline_cache.foz", b"not an archive")
        self.install("362890", "bms_linux", depot=12)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertNotIn("whitelist", self.replayed()[-1])

    def test_installing_the_windows_version_replays_the_title_again(self):
        self.archive("362890", {"bms.exe": [1], "bms_linux": [2]})
        self.install("362890", "bms_linux", depot=12)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed_pipelines(), [2])
        self.install("362890", "bms.exe", depot=13)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 2)
        self.assertNotIn("whitelist", self.replayed()[-1])

    def test_a_title_with_nothing_left_is_not_replayed_but_remembered(self):
        self.archive("362890", {"bms.exe": [1]})
        self.install("362890", "bms_linux", depot=12)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])
        self.assertIn("362890", precache.load_state())

    def test_a_native_title_that_was_replayed_whole_is_left_alone(self):
        self.archive("362890", {"bms.exe": [1], "bms_linux": [2]})
        self.assertTrue(precache.run_once(precache.load_state()))
        self.install("362890", "bms_linux", depot=12)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)

    def test_build_replay_cmd_and_bounded_threads(self):
        expected_bounds = [(None, 1), (1, 1), (2, 1), (4, 2), (8, 4), (12, 6), (32, 6)]
        for cpus, want in expected_bounds:
            with patch.object(os, "cpu_count", return_value=cpus):
                self.assertEqual(precache.replay_threads(), want, f"cpu_count={cpus}")

        f1 = self.foz("2005010", "steam_pipeline_cache.foz")
        f2 = self.foz("2005010", "steamapp_pipeline_cache.foz")
        with patch.object(os, "cpu_count", return_value=16):
            cmd = precache.build_replay_cmd([f1, f2])
        self.assertEqual(cmd, [
            str(self.replayer),
            "--num-threads", "6",
            "--pipeline-timeout", str(precache.PIPELINE_TIMEOUT_SECONDS),
            str(f1),
            str(f2),
        ])
        self.assertNotIn("--master-process", cmd)
        self.assertNotIn("--quiet-slave", cmd)

    def test_retry_budget_progression_exhaustion_and_archive_change(self):
        p = self.foz("2005010", "steam_pipeline_cache.foz", b"v1")
        self.replayer.write_text('#!/bin/sh\necho "$@" >> "%s"\nexit 7\n' % self.calls)
        self.replayer.chmod(0o755)

        appdir = self.steam / "steamapps/shadercache/2005010"
        sig_v1 = precache.signature(appdir, precache.archives(appdir))

        # Failures 1 and 2 increment retries; archive stays pending until MAX_RETRIES is exceeded.
        for expected_retries in (1, 2):
            state = precache.load_state()
            self.assertTrue(precache.run_once(state))
            persisted = json.loads(precache.state_path().read_text())
            self.assertEqual(persisted["2005010"], {"sig": sig_v1, "retries": expected_retries})

        # Failure 3 (retries == MAX_RETRIES): archive is marked done and skipped on subsequent passes.
        self.assertTrue(precache.run_once(precache.load_state()))
        persisted = json.loads(precache.state_path().read_text())
        self.assertEqual(persisted["2005010"], sig_v1)
        self.assertEqual(len(self.replayed()), 3)

        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 3)

        # Updating archive bytes changes the signature and re-enables replay cleanly.
        p.write_bytes(b"v2-fixed")
        self.replayer.write_text('#!/bin/sh\necho "$@" >> "%s"\nexit 0\n' % self.calls)
        self.replayer.chmod(0o755)
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 4)
        sig_v2 = precache.signature(appdir, precache.archives(appdir))
        self.assertEqual(json.loads(precache.state_path().read_text())["2005010"], sig_v2)

    def test_corrupt_persisted_retries_values_coerced_to_zero(self):
        self.foz("2005010", "steam_pipeline_cache.foz", b"v1")
        self.replayer.write_text('#!/bin/sh\necho "$@" >> "%s"\nexit 2\n' % self.calls)
        self.replayer.chmod(0o755)

        appdir = self.steam / "steamapps/shadercache/2005010"
        sig = precache.signature(appdir, precache.archives(appdir))

        for bad_retries in (True, -5, "corrupt", None, 1.5):
            precache.save_state({"2005010": {"sig": sig, "retries": bad_retries}})
            self.assertTrue(precache.run_once(precache.load_state()))
            self.assertEqual(
                json.loads(precache.state_path().read_text())["2005010"],
                {"sig": sig, "retries": 1},
                f"bad_retries={bad_retries!r}",
            )

        # Matching retries count but stale signature resets retry counter.
        precache.save_state({"2005010": {"sig": [["stale.foz", 1, 1]], "retries": 99}})
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(
            json.loads(precache.state_path().read_text())["2005010"],
            {"sig": sig, "retries": 1},
        )

    def test_short_game_interrupting_replay_never_consumes_retry(self):
        self.foz("2005010", "steam_pipeline_cache.foz", b"v1")
        self.replayer.write_text('#!/bin/sh\necho "$@" >> "%s"\nsleep 10\n' % self.calls)
        self.replayer.chmod(0o755)

        # A brief game launch seen inside replay()'s loop, gone before run_once() looks again.
        game_states = iter([set(), set(), {"1167630"}])

        with patch.object(precache, "POLL_SECONDS", 0.05), \
             patch.object(precache, "games_running", side_effect=lambda: next(game_states, set())):
            state = {}
            self.assertFalse(precache.run_once(state))
        self.assertEqual(state, {})
        self.assertFalse(precache.state_path().exists())

    def test_wake_pipe_signal_wakes_wait_or_stop_and_interrupts_replay(self):
        r_fd, w_fd = os.pipe()
        os.set_blocking(r_fd, False)
        os.set_blocking(w_fd, False)
        precache._wake_pipe = (r_fd, w_fd)
        old_term = signal.signal(signal.SIGTERM, precache.request_stop)
        old_int = signal.signal(signal.SIGINT, precache.request_stop)
        try:
            for sig in (signal.SIGTERM, signal.SIGINT):
                precache._stop_requested = False

                def send_sig(signum=sig):
                    time.sleep(0.05)
                    os.kill(os.getpid(), signum)

                threading.Thread(target=send_sig, daemon=True).start()
                started = time.monotonic()
                self.assertFalse(precache.wait_or_stop(10))
                self.assertLess(time.monotonic() - started, 2.0)

            # Signal arriving while replay() is active interrupts without recording a failure retry.
            precache._stop_requested = False
            self.foz("2005010", "steam_pipeline_cache.foz")
            self.replayer.write_text('#!/bin/sh\necho "$@" >> "%s"\nsleep 10\n' % self.calls)
            self.replayer.chmod(0o755)

            def term_once_started():
                while not self.calls.exists():
                    time.sleep(0.02)
                os.kill(os.getpid(), signal.SIGTERM)

            threading.Thread(target=term_once_started, daemon=True).start()
            started = time.monotonic()
            state = {}
            self.assertFalse(precache.run_once(state))
            self.assertLess(time.monotonic() - started, 3.0)
            self.assertEqual(state, {})
        finally:
            signal.signal(signal.SIGTERM, old_term)
            signal.signal(signal.SIGINT, old_int)
            precache._stop_requested = False
            precache._wake_pipe = None
            for fd in (r_fd, w_fd):
                os.close(fd)

    def test_drain_stderr_logs_keywords_and_snapshots_tail_on_failure(self):
        # 1. Direct _drain_stderr keyword forwarding + tail retention (maxlen=20).
        stream = io.StringIO(
            "\n".join([
                "normal progress line",
                "Slow graphics pipeline 0x1234",
                "Pipeline timeout after 15 s",
                "Crashed or hung worker detected",
            ]) + "\n"
        )
        tail = precache.deque(maxlen=20)
        logged = []
        with patch.object(precache, "log", side_effect=logged.append):
            precache._drain_stderr(stream, "2005010", tail)
        self.assertEqual(len(tail), 4)
        self.assertEqual(logged, [
            "2005010: Slow graphics pipeline 0x1234",
            "2005010: Pipeline timeout after 15 s",
            "2005010: Crashed or hung worker detected",
        ])

        # 2. Failure tail logging snapshots tail_lines even if a background writer mutates the deque.
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.replayer.write_text(
            '#!/bin/sh\n'
            'i=1\n'
            'while [ "$i" -le 25 ]; do echo "stderr line $i" >&2; i=$((i + 1)); done\n'
            'exit 3\n'
        )
        self.replayer.chmod(0o755)

        captured = []
        stop_mutator = threading.Event()
        real_deque = precache.deque

        def mutating_deque(*args, **kwargs):
            d = real_deque(*args, **kwargs)
            def spam():
                k = 0
                while not stop_mutator.is_set():
                    d.append(f"concurrent-{k}")
                    k += 1
            threading.Thread(target=spam, daemon=True).start()
            return d

        try:
            with patch.object(precache, "deque", side_effect=mutating_deque), \
                 patch.object(precache, "log", side_effect=captured.append):
                status = precache.replay("2005010", precache.archives(self.steam / "steamapps/shadercache/2005010"))
        finally:
            stop_mutator.set()
        self.assertEqual(status, "failed")
        self.assertTrue(any("replay failed (exit 3)" in line for line in captured))
        self.assertTrue(any("2005010: stderr: " in line for line in captured))



    def test_deep_cgroup_and_vanished_archive_signature(self):
        deep = self.apps / "nested.slice/sub.service/app-steam-app9999-1.scope"
        deep.mkdir(parents=True)
        (deep / "cgroup.procs").write_text("42\n")
        self.assertEqual(precache.games_running(), {"9999"})
        foz = self.foz("8888", "a.foz")
        foz.unlink()
        self.assertEqual(precache.signature(self.steam / "steamapps/shadercache/8888", [foz]), [""])
        self.assertEqual(precache.pending({}, ""), [])


if __name__ == "__main__":
    unittest.main()
