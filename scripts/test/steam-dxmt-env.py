#!/usr/bin/env python3
"""Per-game DXMT MetalFX upscale and FPS cap wrapper (guest/layer/usr/lib/steamac/steam-dxmt-env)."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac/steam-dxmt-env"

FAKE_PROTON = """#!/bin/sh
printf 'ARGV0=%s\\n' "$0" > "$PROTON_OUT"
printf 'ARGS=%s\\n' "$*" >> "$PROTON_OUT"
printf 'SWAPCHAIN=%s\\n' "${DXMT_METALFX_SPATIAL_SWAPCHAIN-<unset>}" >> "$PROTON_OUT"
printf 'MSAA_DISCARD=%s\\n' "${DXMT_MSAA_DISCARD_AFTER_RESOLVE-<unset>}" >> "$PROTON_OUT"
printf 'DXMT_CONFIG=%s\\n' "${DXMT_CONFIG-<unset>}" >> "$PROTON_OUT"
"""


class DxmtEnvTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="steamac-dxmt-env-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.profiles = self.root / ".config/steamac/game-profiles.json"
        self.profiles.parent.mkdir(parents=True)
        self.tool = self.root / "tool"
        self.tool.mkdir()
        self.real_proton = self.root / "stock/proton"
        self.real_proton.parent.mkdir()
        self.real_proton.write_text(FAKE_PROTON)
        self.real_proton.chmod(0o755)
        self.proton = self.tool / "proton"
        self.proton.symlink_to(self.real_proton)
        self.out = self.root / "out"

    def write_profiles(self, games):
        self.profiles.write_text(json.dumps({"v": 1, "games": games}))

    def run_env(self, *args, extra_env=None):
        self.out.unlink(missing_ok=True)
        env = dict(os.environ, HOME=str(self.root), PROTON_OUT=str(self.out))
        for k in ("STEAM_COMPAT_APP_ID", "SteamAppId", "STEAM_COMPAT_DATA_PATH",
                  "DXMT_CONFIG", "DXMT_METALFX_SPATIAL_SWAPCHAIN", "DXMT_MSAA_DISCARD_AFTER_RESOLVE",
                  "STEAMAC_GAME_PROFILES", "STEAMAC_CMDLINE"):
            env.pop(k, None)
        env["STEAMAC_CMDLINE"] = str(self.root / "no-cmdline")
        if extra_env:
            for k, v in extra_env.items():
                if v is None:
                    env.pop(k, None)
                else:
                    env[k] = v
        result = subprocess.run([str(SCRIPT), str(self.proton), *args], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        parsed = {}
        for line in self.out.read_text().splitlines():
            k, v = line.split("=", 1)
            parsed[k] = v
        return parsed, result.stderr

    def test_missing_empty_and_corrupt_profiles_pass_through(self):
        env = {"STEAM_COMPAT_APP_ID": "894020"}
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env=env)
        self.assertEqual(out["ARGV0"], str(self.proton))
        self.assertEqual(out["ARGS"], "waitforexitandrun game.exe")
        self.assertEqual(out["SWAPCHAIN"], "<unset>")
        self.assertEqual(out["DXMT_CONFIG"], "<unset>")

        self.profiles.write_text("")
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env=env)
        self.assertEqual(out["DXMT_CONFIG"], "<unset>")

        self.profiles.write_text("{broken")
        out, err = self.run_env("waitforexitandrun", "game.exe", extra_env=env)
        self.assertIn("ignoring", err)
        self.assertEqual(out["DXMT_CONFIG"], "<unset>")

    def test_applies_upscale_and_fps_and_preserves_proton_symlink_argv0(self):
        self.write_profiles({"894020": {"gfx": "dxmt", "dxmt_upscale": 1.5, "dxmt_fps": 60}})
        for verb in ("waitforexitandrun", "run", "runinprefix"):
            with self.subTest(verb=verb):
                out, _ = self.run_env(verb, "game.exe", extra_env={"STEAM_COMPAT_APP_ID": "894020"})
                self.assertEqual(out["ARGV0"], str(self.proton))
                self.assertEqual(out["SWAPCHAIN"], "1")
                self.assertEqual(out["DXMT_CONFIG"], "d3d11.metalSpatialUpscaleFactor=1.5;d3d11.preferredMaxFrameRate=60")

    def test_upscale_formatting_preserves_small_fractions_and_integers(self):
        self.write_profiles({"894020": {"gfx": "dxmt", "dxmt_upscale": 2}})
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"SteamAppId": "894020"})
        self.assertEqual(out["SWAPCHAIN"], "1")
        self.assertEqual(out["DXMT_CONFIG"], "d3d11.metalSpatialUpscaleFactor=2.0")

        self.write_profiles({"894020": {"gfx": "dxmt", "dxmt_upscale": 1.0000001}})
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"SteamAppId": "894020"})
        self.assertEqual(out["SWAPCHAIN"], "1")
        self.assertEqual(out["DXMT_CONFIG"], "d3d11.metalSpatialUpscaleFactor=1.0000001")

    def test_fps_alone_does_not_enable_spatial_swapchain(self):
        self.write_profiles({"894020": {"gfx": "dxmt", "dxmt_fps": 90}})
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"SteamAppId": "894020"})
        self.assertEqual(out["SWAPCHAIN"], "<unset>")
        self.assertEqual(out["DXMT_CONFIG"], "d3d11.preferredMaxFrameRate=90")

    def test_skips_getcompatpath_and_getnativepath(self):
        self.write_profiles({"894020": {"gfx": "dxmt", "dxmt_upscale": 1.5, "dxmt_fps": 60}})
        for verb in ("getcompatpath", "getnativepath"):
            with self.subTest(verb=verb):
                out, _ = self.run_env(verb, "/", extra_env={"STEAM_COMPAT_APP_ID": "894020"})
                self.assertEqual(out["SWAPCHAIN"], "<unset>")
                self.assertEqual(out["DXMT_CONFIG"], "<unset>")

    def test_prepends_before_existing_dxmt_config_and_uses_setdefault_for_swapchain(self):
        self.write_profiles({"894020": {"gfx": "dxmt", "dxmt_upscale": 1.33, "dxmt_fps": 60}})
        out, _ = self.run_env(
            "waitforexitandrun", "game.exe",
            extra_env={
                "SteamAppId": "894020",
                "DXMT_METALFX_SPATIAL_SWAPCHAIN": "0",
                "DXMT_CONFIG": "d3d11.compilerThreads=8;d3d11.preferredMaxFrameRate=120;",
            },
        )
        self.assertEqual(out["SWAPCHAIN"], "0")
        self.assertEqual(
            out["DXMT_CONFIG"],
            "d3d11.metalSpatialUpscaleFactor=1.33;d3d11.preferredMaxFrameRate=60;"
            "d3d11.compilerThreads=8;d3d11.preferredMaxFrameRate=120",
        )

    def test_non_dxmt_and_invalid_values_ignored(self):
        self.write_profiles({
            "1": {"gfx": "vulkan", "dxmt_upscale": 1.5, "dxmt_fps": 60},
            "2": {"dxmt_upscale": 1.5, "dxmt_fps": 60},
            "3": {"gfx": "dxmt", "dxmt_upscale": 1.0, "dxmt_fps": 0},
            "4": {"gfx": "dxmt", "dxmt_upscale": 2.1, "dxmt_fps": 241},
            "5": {"gfx": "dxmt", "dxmt_upscale": True, "dxmt_fps": False},
            "6": {"gfx": "dxmt", "dxmt_upscale": "1.5", "dxmt_fps": 60.5},
        })
        for appid in ("1", "2", "3", "4", "5", "6"):
            with self.subTest(appid=appid):
                out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"STEAM_COMPAT_APP_ID": appid})
                self.assertEqual(out["SWAPCHAIN"], "<unset>")
                self.assertEqual(out["DXMT_CONFIG"], "<unset>")

    def test_appid_resolution_and_live_reload_across_launches(self):
        self.write_profiles({"570": {"gfx": "dxmt", "dxmt_upscale": 1.25}})
        # Fallback to STEAM_COMPAT_DATA_PATH when neither appid env is set
        out, _ = self.run_env("waitforexitandrun", "game.exe",
                              extra_env={"STEAM_COMPAT_DATA_PATH": "/tmp/compatdata/570"})
        self.assertEqual(out["DXMT_CONFIG"], "d3d11.metalSpatialUpscaleFactor=1.25")
        # Explicit SteamAppId=0 disables fallback
        out, _ = self.run_env("waitforexitandrun", "game.exe",
                              extra_env={"SteamAppId": "0", "STEAM_COMPAT_DATA_PATH": "/tmp/compatdata/570"})
        self.assertEqual(out["DXMT_CONFIG"], "<unset>")
        # Live edit reflected immediately on next launch
        self.write_profiles({"570": {"gfx": "dxmt", "dxmt_upscale": 2.0, "dxmt_fps": 40}})
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"SteamAppId": "570"})
        self.assertEqual(out["DXMT_CONFIG"], "d3d11.metalSpatialUpscaleFactor=2.0;d3d11.preferredMaxFrameRate=40")

    def test_msaa_discard_cmdline_injection_and_overrides(self):
        cmdline = self.root / "cmdline"
        self.profiles.unlink(missing_ok=True)

        # Absent cmdline file -> unset
        out, _ = self.run_env("waitforexitandrun", "game.exe")
        self.assertEqual(out["MSAA_DISCARD"], "<unset>")

        # steamac.dxmt_msaa_discard=1 injects even without game-profiles.json or appid
        cmdline.write_text("console=hvc0 steamac.dxmt_msaa_discard=1 quiet\n")
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"STEAMAC_CMDLINE": str(cmdline)})
        self.assertEqual(out["MSAA_DISCARD"], "1")

        # =0 leaves it unset
        cmdline.write_text("console=hvc0 steamac.dxmt_msaa_discard=0\n")
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"STEAMAC_CMDLINE": str(cmdline)})
        self.assertEqual(out["MSAA_DISCARD"], "<unset>")

        # Last cmdline token wins
        cmdline.write_text("steamac.dxmt_msaa_discard=1 steamac.dxmt_msaa_discard=0\n")
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"STEAMAC_CMDLINE": str(cmdline)})
        self.assertEqual(out["MSAA_DISCARD"], "<unset>")

        cmdline.write_text("steamac.dxmt_msaa_discard=0 steamac.dxmt_msaa_discard=1\n")
        out, _ = self.run_env("waitforexitandrun", "game.exe", extra_env={"STEAMAC_CMDLINE": str(cmdline)})
        self.assertEqual(out["MSAA_DISCARD"], "1")

        # Explicit user env DXMT_MSAA_DISCARD_AFTER_RESOLVE=0 is preserved
        out, _ = self.run_env(
            "waitforexitandrun", "game.exe",
            extra_env={"STEAMAC_CMDLINE": str(cmdline), "DXMT_MSAA_DISCARD_AFTER_RESOLVE": "0"},
        )
        self.assertEqual(out["MSAA_DISCARD"], "0")

        # Non-launch verbs skip injection
        for verb in ("getcompatpath", "getnativepath"):
            with self.subTest(verb=verb):
                out, _ = self.run_env(verb, "/", extra_env={"STEAMAC_CMDLINE": str(cmdline)})
                self.assertEqual(out["MSAA_DISCARD"], "<unset>")


if __name__ == "__main__":
    unittest.main()
