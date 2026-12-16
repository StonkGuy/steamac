#!/usr/bin/env python3
"""Host-side checks of steam-shader-precache: which archives it replays, when it stops for a game,
and what it remembers."""
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

# Loading the hook must not leave a __pycache__ in guest/layer (it would ship in the layer).
sys.dont_write_bytecode = True

path = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac/steam-shader-precache"
loader = importlib.machinery.SourceFileLoader("steam_shader_precache", str(path))
spec = importlib.util.spec_from_loader(loader.name, loader)
precache = importlib.util.module_from_spec(spec)
loader.exec_module(precache)


class PrecacheTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.steam = root / "Steam"
        self.cgroup = root / "cgroup"
        self.apps = root / "cgroup/user.slice/user-1000.slice/user@1000.service/app.slice"
        self.apps.mkdir(parents=True)
        self.calls = root / "calls"
        self.replayer = root / "fossilize-replay"
        # Records its arguments; sleeps for $FAKE_SECONDS.
        self.replayer.write_text('#!/bin/sh\necho "$@" >> "%s"\nsleep "${FAKE_SECONDS:-0}"\n' % self.calls)
        self.replayer.chmod(0o755)
        self.env = patch.dict(os.environ, {
            "STEAMAC_STEAM_ROOT": str(self.steam), "STEAMAC_GFX_STATE": str(root / "state"),
            "STEAMAC_CGROUP_ROOT": str(self.cgroup), "STEAMAC_REPLAYER": str(self.replayer)})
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

    def test_steam_scopes_are_not_games(self):
        self.scope(0)
        self.scope(769)
        self.scope(2005010, procs="")
        self.assertFalse(precache.game_running())
        self.scope(2005010)
        self.assertTrue(precache.game_running())

    def test_nothing_replays_while_a_game_runs(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.scope(1167630)
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])

    def test_a_game_starting_stops_the_replay_and_it_runs_again_later(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        os.environ["FAKE_SECONDS"] = "30"

        def game_starts_once_replaying():
            while not self.calls.exists():
                time.sleep(0.05)
            self.scope(1167630)

        threading.Thread(target=game_starts_once_replaying, daemon=True).start()
        started = time.monotonic()
        with patch.object(precache, "POLL_SECONDS", 0.1):
            self.assertFalse(precache.run_once(precache.load_state()))
        self.assertLess(time.monotonic() - started, 10, "the replay was not stopped")
        self.assertNotIn("2005010", json.loads(precache.state_path().read_text()) if precache.state_path().exists() else {})
        # The game exits: the title is replayed again.
        (self.apps / "app-steam-app1167630-4242.scope/cgroup.procs").write_text("")
        os.environ["FAKE_SECONDS"] = "0"
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 2)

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

        # Simulate a brief game launch detected inside replay()'s loop that exits before
        # stop_process_group returns / before run_once() checks game_running().
        game_states = iter([False, True, False, False])
        orig_stop = precache.stop_process_group

        def stop_and_exit_game(proc):
            orig_stop(proc)

        with patch.object(precache, "POLL_SECONDS", 0.05), \
             patch.object(precache, "game_running", side_effect=lambda: next(game_states, False)), \
             patch.object(precache, "stop_process_group", side_effect=stop_and_exit_game):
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
        self.assertTrue(precache.game_running())
        foz = self.foz("8888", "a.foz")
        foz.unlink()
        self.assertEqual(precache.signature(self.steam / "steamapps/shadercache/8888", [foz]), [])


if __name__ == "__main__":
    unittest.main()
