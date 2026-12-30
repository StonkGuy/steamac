#!/usr/bin/env python3
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
import unittest.mock


ROOT = Path(__file__).resolve().parents[2]
HOOK = ROOT / "guest/layer/usr/lib/steamac/steam-fex-eac"
COMPAT = ROOT / "guest/layer/usr/lib/steamac/steam-compat-default"
RUN = ROOT / "guest/layer/usr/lib/steamac/eac-launch"
FILES = ("FEXCompatTool", "VERSIONS.txt", "ConfigTemplate.json")
BINS = ("FEX", "FEXBash", "FEXGetConfig", "FEXOfflineCompiler", "FEXServer", "FEXServerManager", "FEXpidof")


class GameSetupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.steam = self.home / ".local/share/Steam"
        self.tool = self.steam / "steamapps/common/FEX-Emu"
        self.stage = self.home / "fex-eac-work/stage"
        self.cmdline = self.home / "cmdline"
        self.cmdline.write_text("steamac.fex_eac=1")
        self.env = dict(os.environ, HOME=str(self.home), STEAMAC_CMDLINE=str(self.cmdline),
                        STEAMAC_FEX_DIR=str(ROOT / "fex-eac"), XDG_STATE_HOME=str(self.home / "state"),
                        XDG_DATA_HOME=str(self.home / ".local/share"), PYTHONDONTWRITEBYTECODE="1")
        for key in ("STEAMAC_GFX_STATE", "STEAMAC_STEAM_ROOT", "STEAMAC_DXMT_DIR"):
            self.env.pop(key, None)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        (self.bin / "pgrep").write_text("#!/bin/sh\nexit 1\n")
        (self.bin / "systemctl").write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$HOME/service-calls"\n')
        for file in self.bin.iterdir():
            file.chmod(0o755)
        self.env["PATH"] = str(self.bin) + os.pathsep + os.environ["PATH"]
        self.source = next(line.split("=", 1)[1] for line in (ROOT / "fex-eac/build-fex.sh").read_text().splitlines()
                           if line.startswith("FEX_EAC_SHA="))
        self.seed(self.tool, "FEX-valve")
        self.seed(self.stage, "FEX-patched")
        (self.stage / ".steamac-fex-source").write_text(self.source + "\n")

    def seed(self, root, value):
        (root / "usr/bin").mkdir(parents=True)
        for name in BINS:
            (root / "usr/bin" / name).write_text(value + " " + name)
        for name in FILES:
            (root / name).write_text("FEX describe\t" + value + "\n" if name == "VERSIONS.txt" else value)

    def hook(self, *args, expected=0):
        result = subprocess.run([sys.executable, "-B", str(HOOK), *args], env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def test_disabled_does_not_change_steam_or_schedule_build(self):
        self.cmdline.write_text("steamac.fex_eac=0")
        before = (self.tool / "usr/bin/FEX").read_bytes()
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_bytes(), before)
        self.assertFalse((self.home / "service-calls").exists())

    def test_missing_or_unverified_stage_requests_background_build(self):
        (self.stage / ".steamac-fex-source").unlink()
        output = self.hook()
        self.assertIn("--user start --no-block steamac-fex-build.service", (self.home / "service-calls").read_text())
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-valve FEX")
        self.assertIn("Preparing", output)

    def test_staged_runtime_installs_and_repairs_steam_update(self):
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-patched FEX")
        before = (self.tool / "usr/bin/FEX").stat().st_mtime_ns
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").stat().st_mtime_ns, before)
        for name in BINS:
            (self.tool / "usr/bin" / name).write_text("FEX-valve-update " + name)
        (self.tool / "VERSIONS.txt").write_text("FEX describe\tFEX-valve-update\n")
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-patched FEX")

    def test_disabled_restores_only_our_installed_runtime(self):
        self.hook()
        self.cmdline.write_text("steamac.fex_eac=0")
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-valve FEX")
        self.cmdline.write_text("steamac.fex_eac=1")
        self.hook()
        (self.tool / "usr/bin/FEX").write_text("foreign-runtime")
        self.cmdline.write_text("steamac.fex_eac=0")
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "foreign-runtime")
        self.assertFalse((self.home / "state/steamac/fex-eac/installed.json").exists())

    def test_disabled_keeps_a_new_steam_runtime_without_repeated_errors(self):
        self.hook()
        for name in BINS:
            (self.tool / "usr/bin" / name).write_text("FEX-valve-update " + name)
        self.cmdline.write_text("steamac.fex_eac=0")
        self.hook()
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-valve-update FEX")
        self.assertFalse((self.home / "state/steamac/fex-eac/installed.json").exists())

    def test_restore_keeps_the_last_steam_update(self):
        self.hook()
        for name in BINS:
            (self.tool / "usr/bin" / name).write_text("FEX-valve-update " + name)
        (self.tool / "VERSIONS.txt").write_text("FEX describe\tFEX-valve-update\n")
        self.hook()
        self.cmdline.write_text("steamac.fex_eac=0")
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-valve-update FEX")

    def test_rebuilt_stage_does_not_replace_the_original_backup(self):
        self.hook()
        for name in BINS:
            (self.stage / "usr/bin" / name).write_text("FEX-rebuilt " + name)
        (self.stage / "VERSIONS.txt").write_text("FEX describe\tFEX-rebuilt\n")
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-rebuilt FEX")
        self.cmdline.write_text("steamac.fex_eac=0")
        self.hook()
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-valve FEX")

    def test_status_detects_replaced_runtime(self):
        self.hook()
        (self.tool / "usr/bin/FEX").write_text("replaced")
        output = self.hook("status")
        self.assertIn("changed", output)
        self.assertNotIn("Runtime installed", output)

    def watch(self, *steps):
        """Runs the watcher for one look per step; each step runs before the next look."""
        steps = list(steps)
        with unittest.mock.patch.dict(os.environ, self.env, clear=True):
            hook = runpy.run_path(str(HOOK))
            hook["watch"](rounds=len(steps) + 1, sleep=lambda _: steps.pop(0)() if steps else None)

    def steam_update(self, version="FEX-valve-update"):
        for name in BINS:
            (self.tool / "usr/bin" / name).write_text(version + " " + name)
        (self.tool / "VERSIONS.txt").write_text("FEX describe\t" + version + "\n")

    def test_watch_reinstalls_after_an_update_while_steam_runs(self):
        self.hook()
        nothing = lambda: None
        fex = self.tool / "usr/bin/FEX"
        looks = []
        self.watch(nothing, self.steam_update, lambda: looks.append(fex.read_text()), nothing, nothing)
        self.assertEqual(looks, ["FEX-valve-update FEX"])  # one look alone does not act: Steam may still be copying
        self.assertEqual(fex.read_text(), "FEX-patched FEX")
        self.assertIn("Runtime installed again", self.hook("status"))
        # Off restores the build Steam updated to, not the one before it.
        self.cmdline.write_text("steamac.fex_eac=0")
        self.hook()
        self.assertEqual(fex.read_text(), "FEX-valve-update FEX")

    def test_watch_waits_for_the_game_to_end(self):
        self.hook()
        self.steam_update()
        pgrep = self.bin / "pgrep"
        pgrep.write_text('#!/bin/sh\n[ "$2" = FEXServer ]\n')
        nothing = lambda: None
        fex = self.tool / "usr/bin/FEX"
        looks = []
        def game_ends():
            looks.append(fex.read_text())
            pgrep.write_text("#!/bin/sh\nexit 1\n")
        self.watch(nothing, nothing, nothing, game_ends, nothing)
        self.assertEqual(looks, ["FEX-valve-update FEX"])
        self.assertEqual(fex.read_text(), "FEX-patched FEX")

    def test_watch_leaves_a_runtime_we_did_not_install(self):
        self.watch(*[lambda: None] * 4)
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-valve FEX")
        self.hook()
        self.steam_update()
        (self.stage / ".steamac-fex-source").write_text("older\n")
        self.watch(*[lambda: None] * 4)
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-valve-update FEX")

    def test_running_steam_prevents_runtime_and_config_changes(self):
        (self.bin / "pgrep").write_text('#!/bin/sh\n[ "$2" = steam ]\n')
        self.hook(expected=1)
        self.assertEqual((self.tool / "usr/bin/FEX").read_text(), "FEX-valve FEX")

    def test_vrchat_options_are_scoped_and_user_options_survive(self):
        (self.steam / "steamapps/appmanifest_438100.acf").write_text('"AppState" { "appid" "438100" }')
        (self.steam / "steamapps/common/Proton - Experimental").mkdir()
        (self.steam / "steamapps/common/Proton EasyAntiCheat Runtime").mkdir()
        config = self.steam / "config/config.vdf"
        config.parent.mkdir()
        config.write_text('"InstallConfigStore" { "Software" { "Valve" { "Steam" { "Other" "keep" } } } }\n')
        account = self.steam / "userdata/123/config/localconfig.vdf"
        account.parent.mkdir(parents=True)
        original = '"UserLocalConfigStore" { "Other" { "438100" { "LaunchOptions" "keep" } } "Software" { "Valve" { "Steam" { "apps" { "438100" { "name" "VRChat" } "9" { "LaunchOptions" "other" } } } } } }\n'
        account.write_text(original)
        self.hook()
        changed = account.read_text()
        self.assertIn('/usr/lib/steamac/eac-launch', changed)
        self.assertIn('"LaunchOptions" "keep"', changed)
        self.assertIn('"LaunchOptions" "other"', changed)
        self.assertIn('proton_experimental', config.read_text())
        self.assertEqual(Path(str(account) + ".steamac-fex-backup").read_text(), original)
        account.write_text(changed.replace('"/usr/lib/steamac/eac-launch 438100 %command%"', '"user-options"'))
        user = account.read_bytes()
        self.hook()
        self.assertEqual(account.read_bytes(), user)

    def test_first_setup_selects_proton_before_fex_is_downloaded(self):
        (self.tool / "VERSIONS.txt").unlink()
        (self.stage / ".steamac-fex-source").unlink()
        (self.steam / "steamapps/appmanifest_438100.acf").write_text('"AppState" { "appid" "438100" }')
        for name in ("Proton - Experimental", "Proton EasyAntiCheat Runtime"):
            (self.steam / "steamapps/common" / name).mkdir()
        config = self.steam / "config/config.vdf"
        config.parent.mkdir()
        config.write_text('"InstallConfigStore" { "Software" { "Valve" { "Steam" { } } } }')
        self.hook()
        self.assertIn("proton_experimental", config.read_text())

    def vrchat_installed(self, mapping=""):
        (self.steam / "steamapps/appmanifest_438100.acf").write_text('"AppState" { "appid" "438100" }')
        for name in ("Proton - Experimental", "Proton EasyAntiCheat Runtime"):
            (self.steam / "steamapps/common" / name).mkdir()
        config = self.steam / "config/config.vdf"
        config.parent.mkdir()
        config.write_text('"InstallConfigStore" { "Software" { "Valve" { "Steam" { "CompatToolMapping" { '
                          + mapping + '"7" { "name" "proton_10" "config" "" "priority" "250" } } } } } }\n')
        return config

    def dxmt_profile(self, *appids):
        profiles = self.home / ".config/steamac/game-profiles.json"
        profiles.parent.mkdir(parents=True, exist_ok=True)
        profiles.write_text(json.dumps({"v": 1, "games": {a: {"gfx": "dxmt"} for a in appids}}))
        self.env["XDG_RUNTIME_DIR"] = str(self.home / "run")

    def seed_x86_dxmt(self):
        payload = self.home / "dxmt"
        (payload / "x86_64-unix").mkdir(parents=True, exist_ok=True)
        (payload / "x86_64-unix/winemetal.so").write_bytes(b"x86-64 winemetal")
        self.env["STEAMAC_DXMT_DIR"] = str(payload)

    def test_dxmt_profile_hands_our_vrchat_mapping_to_the_dxmt_setup(self):
        self.seed_x86_dxmt()
        config = self.vrchat_installed()
        self.hook()
        self.assertIn("proton_experimental", config.read_text())
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt")
        self.dxmt_profile("438100")
        self.assertIn("left to the DXMT setup", self.hook())
        text = config.read_text()
        self.assertNotIn("proton_experimental", text)
        self.assertNotIn('"438100"', text)
        self.assertIn('"proton_10"', text)
        self.hook()
        self.assertNotIn("proton_experimental", config.read_text())

    def test_dxmt_profile_keeps_a_tool_the_user_chose(self):
        config = self.vrchat_installed('"438100" { "name" "proton_experimental" "config" "" "priority" "250" } ')
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt")
        self.dxmt_profile("438100")
        before = config.read_bytes()
        self.hook()
        self.assertEqual(config.read_bytes(), before)

    def test_vulkan_boot_or_other_profile_keeps_proton_experimental(self):
        config = self.vrchat_installed()
        self.dxmt_profile("7")
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt")
        self.hook()
        self.assertIn("proton_experimental", config.read_text())
        self.dxmt_profile("438100")
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=vulkan")
        self.hook()
        self.assertIn("proton_experimental", config.read_text())

    def test_dxmt_to_vulkan_switch_reclaims_vrchat_mapping_to_proton_experimental(self):
        config = self.vrchat_installed()
        compat_fixture = runpy.run_path(str(Path(__file__).with_name("steam-compat-default.py")))
        (self.steam / "appcache").mkdir(parents=True, exist_ok=True)
        (self.steam / "appcache/appinfo.vdf").write_bytes(compat_fixture["appinfo_v29"]({"438100": ("Game", "windows")}))
        (self.steam / "steamapps/libraryfolders.vdf").write_text(
            '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"/x"\n\t\t"apps"\n\t\t{\n\t\t\t"438100"\t\t"1"\n\t\t}\n\t}\n}\n')
        payload = self.home / "dxmt"
        (payload / "x86_64-unix").mkdir(parents=True)
        (payload / "x86_64-unix/winemetal.so").write_bytes(b"x86-64 winemetal")
        self.env["STEAMAC_DXMT_DIR"] = str(payload)

        def compat():
            result = subprocess.run([sys.executable, "-B", str(COMPAT)], env=self.env, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        def mapped():
            return compat_fixture["compat"].mappings(compat_fixture["vdf_entries"](config.read_text()))

        # Boot 1: DXMT with VRChat profile selects DXMT -> steam-compat-default maps 438100
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt")
        self.dxmt_profile("438100")
        self.hook()
        compat()
        mappings = mapped()
        self.assertEqual(mappings["438100"]["name"], "proton_10")

        # Boot 2: switch to Vulkan -> steam-fex-eac runs first and reclaims 438100 back to proton_experimental
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=vulkan")
        self.hook()
        compat()
        mappings = mapped()
        self.assertEqual(mappings["438100"]["name"], "proton_experimental")

        # Boot 3: back to DXMT, then drop VRChat's DXMT profile -> also reclaims to proton_experimental
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt")
        self.hook()
        compat()
        self.assertEqual(mapped()["438100"]["name"], "proton_10")
        self.dxmt_profile()
        self.hook()
        compat()
        self.assertEqual(mapped()["438100"]["name"], "proton_experimental")

    def test_new_dxmt_payload_keeps_vrchat_on_the_dxmt_tool(self):
        # An app update replaces the layer's DXMT: the installed tool is stale until steam-gfx-path stages the new one.
        config = self.vrchat_installed()
        compat_fixture = runpy.run_path(str(Path(__file__).with_name("steam-compat-default.py")))
        tool_fixture = runpy.run_path(str(Path(__file__).with_name("steam-dxmt-tool.py")))
        (self.steam / "appcache").mkdir(parents=True, exist_ok=True)
        (self.steam / "appcache/appinfo.vdf").write_bytes(compat_fixture["appinfo_v29"]({"438100": ("Game", "windows")}))
        (self.steam / "steamapps/libraryfolders.vdf").write_text(
            '"libraryfolders" { "0" { "path" "/x" "apps" { "438100" "1" } } }\n')
        payload = self.home / "dxmt"
        tool_fixture["make_fixture"](self.steam, payload, tool_fixture["VARIANTS"]["x86_64"])
        self.env["STEAMAC_DXMT_DIR"] = str(payload)
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt")
        self.dxmt_profile("438100")
        layer = ROOT / "guest/layer/usr/lib"
        # steam-gfx-path stages the tool through steam-dxmt-tool; the hooks run in the unit's order
        hooks = {"steam-gfx-path": "steam-dxmt-tool", "steam-fex-eac": "steam-fex-eac",
                 "steam-compat-default": "steam-compat-default"}
        order = [Path(line.split()[0]).name for line in (layer / "systemd/user/steam.service.d/50-steamac.conf")
                 .read_text().splitlines() if line.startswith("ExecStartPre=")]
        order = [hooks[name] for name in order if name in hooks]
        self.assertCountEqual(order, hooks.values())

        def boot():
            for name in order:
                result = subprocess.run([sys.executable, "-B", str(layer / "steamac" / name)],
                                        env=self.env, text=True, capture_output=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            mapped = compat_fixture["compat"].mappings(compat_fixture["vdf_entries"](config.read_text()))
            return mapped["438100"]["name"]

        self.assertEqual(boot(), "steamac_dxmt_x86_64")
        with (payload / "x86_64-unix/winemetal.so").open("ab") as winemetal:
            winemetal.write(b"next release")
        self.assertEqual(boot(), "steamac_dxmt_x86_64")

    def test_keeping_user_tool_still_sets_missing_launch_options(self):
        self.vrchat_installed('"438100" { "name" "proton_10" "config" "" "priority" "250" } ')
        a1 = self.steam / "userdata/123/config/localconfig.vdf"
        a1.parent.mkdir(parents=True)
        a1.write_text('"UserLocalConfigStore" { "Software" { "Valve" { "Steam" { "apps" { "438100" { "LastPlayed" "1" } } } } } }\n')
        a2 = self.steam / "userdata/456/config/localconfig.vdf"
        a2.parent.mkdir(parents=True)
        a2.write_text('"UserLocalConfigStore" { "Software" { "Valve" { "Steam" { "apps" { "438100" { "LaunchOptions" "custom %command%" } } } } } }\n')
        self.hook()
        self.assertIn('/usr/lib/steamac/eac-launch 438100 %command%', a1.read_text())
        self.assertIn('"LaunchOptions" "custom %command%"', a2.read_text())

    def test_manual_proton_experimental_kept_after_prior_handoff(self):
        self.seed_x86_dxmt()
        config = self.vrchat_installed()
        self.hook()  # writes proton_experimental + .steamac-fex-backup + vrchat-compat-tool
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt")
        self.dxmt_profile("438100")
        self.hook()  # hands off to DXMT setup
        self.assertNotIn("proton_experimental", config.read_text())
        # User later chooses Proton Experimental manually in Steam; .steamac-fex-backup still exists.
        config.write_text('"InstallConfigStore" { "Software" { "Valve" { "Steam" { "CompatToolMapping" { '
                          '"438100" { "name" "proton_experimental" "config" "" "priority" "250" } } } } } }\n')
        before = config.read_bytes()
        self.hook()
        self.assertEqual(config.read_bytes(), before)

    def test_wrapper_preserves_command_arguments_and_exit_status(self):
        runtime = self.steam / "steamapps/common/Proton EasyAntiCheat Runtime"
        runtime.mkdir()
        command = ["python3", "-c", "import json,os,sys; print(json.dumps([sys.argv[1:],os.environ.get('EAC_LAUNCHERDIR'),os.environ.get('PROTON_EAC_RUNTIME')])); sys.exit(7)", "two words", "$(false)"]
        result = subprocess.run(["bash", str(RUN), "438100", *command], env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 7, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(data[0], ["two words", "$(false)"])
        self.assertEqual(data[1], str(self.steam / "steamapps/compatdata/438100/pfx/drive_c/users/steamuser/AppData/Roaming/EasyAntiCheat"))
        self.assertEqual(data[2], str(runtime))

    def test_wrapper_bounds_dxmt_compile_workers_with_the_reported_topology(self):
        (self.steam / "steamapps/common/Proton EasyAntiCheat Runtime").mkdir()
        show = ["python3", "-c", "import os; print(os.environ.get('WINE_CPU_TOPOLOGY', '')); print(os.environ.get('DXMT_CONFIG', ''))"]
        env = dict(self.env, DXMT_CONFIG="d3d11.metalSpatialUpscaleFactor = 1.5")
        env.pop("WINE_CPU_TOPOLOGY", None)
        result = subprocess.run(["bash", str(RUN), "438100", *show], env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        topology, config = result.stdout.splitlines()
        cpus = int(subprocess.run(["getconf", "_NPROCESSORS_ONLN"], text=True, capture_output=True).stdout)
        self.assertTrue(topology.startswith("16:"))
        self.assertEqual(config, "d3d11.compilerThreads = %d;d3d11.metalSpatialUpscaleFactor = 1.5" % max(2, cpus - 1))
        # a topology the user set is theirs; DXMT's compile pool is still bounded unless already configured
        env["WINE_CPU_TOPOLOGY"] = "4:0,1,2,3"
        result = subprocess.run(["bash", str(RUN), "438100", *show], env=env, text=True, capture_output=True)
        self.assertEqual(
            result.stdout.splitlines(),
            ["4:0,1,2,3", "d3d11.compilerThreads = %d;d3d11.metalSpatialUpscaleFactor = 1.5" % max(2, cpus - 1)],
        )
        # explicit d3d11.compilerThreads in DXMT_CONFIG is never overwritten
        env["DXMT_CONFIG"] = "d3d11.compilerThreads = 3;d3d11.metalSpatialUpscaleFactor = 1.5"
        result = subprocess.run(["bash", str(RUN), "438100", *show], env=env, text=True, capture_output=True)
        self.assertEqual(
            result.stdout.splitlines(),
            ["4:0,1,2,3", "d3d11.compilerThreads = 3;d3d11.metalSpatialUpscaleFactor = 1.5"],
        )

    def test_wrapper_disabled_leaves_environment_and_command_intact(self):
        self.cmdline.write_text("steamac.fex_eac=0")
        result = subprocess.run(["bash", str(RUN), "438100", "python3", "-c", "import os; print(os.environ.get('EAC_LAUNCHERDIR', 'unset'))"],
                                env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "unset")



    def test_var_assignment_launch_options_wrapped_without_losing_vars(self):
        self.vrchat_installed()
        acc = self.steam / "userdata/123/config/localconfig.vdf"
        acc.parent.mkdir(parents=True, exist_ok=True)
        acc.write_text('"UserLocalConfigStore" { "Software" { "Valve" { "Steam" { "apps" { "438100" { "LaunchOptions" "PROTON_LOG=1 %command% -no-vr" } } } } } }\n')
        self.hook()
        self.assertIn("PROTON_LOG=1 /usr/lib/steamac/eac-launch 438100 %command% -no-vr", acc.read_text())

    def test_missing_x86_dxmt_blocks_handoff_and_disabled_reclaims_ours(self):
        config = self.vrchat_installed()
        self.env["STEAMAC_DXMT_DIR"] = str(self.home / "empty-dxmt")
        self.hook()
        self.assertIn("proton_experimental", config.read_text())
        self.cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt")
        self.dxmt_profile("438100")
        self.hook()
        self.assertIn("proton_experimental", config.read_text())
        self.cmdline.write_text("steamac.fex_eac=0")
        self.hook()
        self.assertNotIn("proton_experimental", config.read_text())


if __name__ == "__main__":
    unittest.main()
