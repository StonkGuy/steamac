#!/usr/bin/env python3
"""guest/layer/usr/lib/steamac/steam-compat-default against Steam files built on the host."""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import struct
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid

SCRIPT = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac/steam-compat-default"
_loader = importlib.machinery.SourceFileLoader("steam_compat_default", str(SCRIPT))
_spec = importlib.util.spec_from_loader(_loader.name, _loader)
assert _spec is not None
compat = importlib.util.module_from_spec(_spec)
sys.dont_write_bytecode = True
sys.path.insert(0, str(SCRIPT.parent))
_loader.exec_module(compat)
from steam_vdf import vdf_entries, vdf_set
tool_fixture = runpy.run_path(str(Path(__file__).with_name("steam-dxmt-tool.py")))
tool_builder = tool_fixture["tool_builder"]
VARIANTS = tool_builder.VARIANTS
NATIVE = VARIANTS["arm64ec"].name
X86 = VARIANTS["x86_64"].name
STAGE = SCRIPT.with_name("stage-d3dmetal-tool.py")
stage = runpy.run_path(str(STAGE))
GPTK = stage["TOOL"]
BOOTSTRAP = {"name": "proton_10", "config": "", "priority": "250"}
DXMT_BOOT = "steamac.gfx=dxmt"
GPTK_BOOT = "steamac.gptk=1"
BOTH = DXMT_BOOT + " " + GPTK_BOOT

CONFIG = '''"InstallConfigStore"
{
\t"Software"
\t{
\t\t"Valve"
\t\t{
\t\t\t"Steam"
\t\t\t{
\t\t\t\t"AutoUpdateWindowEnabled"\t\t"0"
%s\t\t\t\t"SentryFile"\t\t"C:\\\\Steam\\\\ssfn"
\t\t\t}
\t\t}
\t}
}
'''
USER_TOOL = '''\t\t\t\t"CompatToolMapping"
\t\t\t\t{
\t\t\t\t\t"883710"
\t\t\t\t\t{
\t\t\t\t\t\t"name"\t\t"proton_9"
\t\t\t\t\t\t"config"\t\t""
\t\t\t\t\t\t"priority"\t\t"250"
\t\t\t\t\t}
\t\t\t\t}
'''
# appid: (type, oslist)
APPS = {
    "894020": ("Game", "windows"),             # Death's Door: mapped
    "883710": ("Game", "windows"),             # has the user's own tool in USER_TOOL fixtures
    "3564860": ("Demo", "windows"),            # mapped
    "270880": ("Game", "windows,macos,linux"),  # native Linux build: left alone
    "3127680": ("Tool", "linux"),              # Steam's FEX tool: never mapped
    "228980": ("Tool", "windows"),            # Windows tool: still not a game
}


def appinfo_v29(apps):
    """A minimal appinfo.vdf v29: binary KeyValues whose keys index a trailing string table."""
    table = []

    def key(name):
        if name not in table:
            table.append(name)
        return struct.pack("<I", table.index(name))

    def kv(node):
        out = b""
        for name, value in node.items():
            if isinstance(value, dict):
                out += b"\x00" + key(name) + kv(value)
            elif isinstance(value, int):
                out += b"\x02" + key(name) + struct.pack("<i", value)
            else:
                out += b"\x01" + key(name) + value.encode() + b"\0"
        return out + b"\x08"

    body = b""
    for appid, spec in apps.items():
        kind, oslist = spec[0], spec[1]
        app_kv = {"appinfo": {"appid": int(appid), "common": {"name": "x", "type": kind, "oslist": oslist}}}
        if len(spec) > 2:
            app_kv["appinfo"]["config"] = {"launch": spec[2]}
        data = kv(app_kv)
        entry = struct.pack("<IIQ", 2, 0, 0) + b"\0" * 20 + struct.pack("<I", 1) + b"\0" * 20 + data
        body += struct.pack("<II", int(appid), len(entry)) + entry
    body += struct.pack("<I", 0)
    strings = struct.pack("<I", len(table)) + b"".join(name.encode() + b"\0" for name in table)
    header_size = 16
    return struct.pack("<IIq", 0x07564429, 1, header_size + len(body)) + body + strings


class CompatDefaultTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.steam = root / "Steam"
        self.config = self.steam / "config/config.vdf"
        self.marker = root / "state/compat-default.json"
        self.cmdline = root / "cmdline"
        self.boot_id = root / "boot_id"
        self.boot_id.write_text(str(uuid.uuid4()))
        self.neptune = root / "neptune"
        self.profiles = root / ".config/steamac/game-profiles.json"
        self.profiles.parent.mkdir(parents=True)
        self.profiles.write_text(json.dumps({"v": 1, "games": {a: {"gfx": "dxmt"} for a in APPS}}))
        self.payload = root / "payload"
        (self.payload / "x86_64-unix").mkdir(parents=True)
        (self.payload / "x86_64-unix/winemetal.so").write_bytes(b"x86-64 winemetal")
        self.env = dict(os.environ, HOME=str(root), XDG_RUNTIME_DIR=str(root / "runtime"),
                        STEAMAC_STEAM_ROOT=str(self.steam), STEAMAC_GFX_STATE=str(root / "state"),
                        STEAMAC_DXMT_DIR=str(self.payload), STEAMAC_CMDLINE=str(self.cmdline),
                        STEAMAC_BOOT_ID_FILE=str(self.boot_id), STEAMAC_NEPTUNE_DIR=str(self.neptune))
        (self.steam / "appcache").mkdir(parents=True)
        (self.steam / "appcache/appinfo.vdf").write_bytes(appinfo_v29({**APPS, "12120": ("Game", "windows")}))
        (self.steam / "steamapps").mkdir()
        apps = "".join('\t\t\t"%s"\t\t"1"\n' % a for a in APPS)
        (self.steam / "steamapps/libraryfolders.vdf").write_text(
            '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"/x"\n\t\t"apps"\n\t\t{\n' + apps + '\t\t}\n\t}\n}\n')

    def tearDown(self):
        self.tmp.cleanup()

    def run_mode(self, mode, expected_status=0):
        return self.apply(DXMT_BOOT if mode == "dxmt" else "steamac.gfx=vulkan", expected_status)

    def apply(self, boot_flags, expected_status=0):
        self.cmdline.write_text(boot_flags)
        result = subprocess.run([sys.executable, "-B", str(SCRIPT)], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, expected_status, result.stderr)
        return result.stderr

    def write(self, text):
        self.config.parent.mkdir(parents=True, exist_ok=True)
        self.config.write_text(text)

    def mapped(self):
        return compat.mappings(vdf_entries(self.config.read_text()))

    def set_tool(self, appid, tool):
        self.write(vdf_set(self.config.read_text(), (*compat.MAPPING, appid, "name"), tool))

    def stage_gptk(self, expected_status=0):
        self.cmdline.write_text(GPTK_BOOT)
        result = subprocess.run([sys.executable, "-B", str(STAGE), "--boot"], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, expected_status, result.stderr)

    def gptk_fixture(self):
        proton = self.steam / "steamapps/common" / stage["PROTON"]
        for path in ("files/bin-arm64/wine", *stage["OVERLAYS"].values()):
            (proton / path).parent.mkdir(parents=True, exist_ok=True)
            (proton / path).write_text("stock")
        (proton / "proton").write_text(tool_fixture["PROTON"])
        (proton / "toolmanifest.vdf").write_text(tool_builder.COMMANDLINE)
        for file in stage["payload_files"](self.neptune, unified=False):
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(file.relative_to(self.neptune).as_posix())

    def test_windows_games_only(self):
        self.write(CONFIG % "")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped(), {a: BOOTSTRAP for a in ("883710", "894020", "3564860")})
        self.assertIn('"SentryFile"\t\t"C:\\\\Steam\\\\ssfn"', self.config.read_text())
        self.run_mode("dxmt")   # idempotent
        self.assertEqual(len(self.mapped()), 3)
        self.run_mode("vulkan")
        self.assertEqual(self.mapped(), {})
        self.assertFalse(self.marker.exists())

    def test_never_the_wildcard(self):
        self.write(CONFIG % "")
        self.run_mode("dxmt")
        self.assertNotIn("0", self.mapped())
        self.assertNotIn("3127680", self.mapped())

    def test_users_own_tool_kept(self):
        self.write(CONFIG % USER_TOOL)
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["883710"]["name"], "proton_9")
        self.assertEqual(json.loads(self.marker.read_text())["mapped"], {"3564860": "proton_10", "894020": "proton_10"})
        self.run_mode("vulkan")
        self.assertEqual(self.mapped(), {"883710": {"name": "proton_9", "config": "", "priority": "250"}})

    def test_changed_in_steam_after_us(self):
        self.write(CONFIG % "")
        self.run_mode("dxmt")
        self.set_tool("894020", "proton_11-arm64")
        self.assertIn("changed in Steam", self.run_mode("dxmt"))
        self.run_mode("vulkan")
        self.assertEqual(self.mapped(), {"894020": {"name": "proton_11-arm64", "config": "", "priority": "250"}})

    def test_no_config_yet(self):
        self.run_mode("dxmt")
        self.run_mode("vulkan")
        self.assertFalse(self.config.exists())
        self.assertFalse(self.marker.exists())

    def test_unterminated_quotes_leave_configs_and_marker_untouched(self):
        self.write(CONFIG % "")
        folders = self.steam / "steamapps/libraryfolders.vdf"
        originals = {path: path.read_bytes() for path in (self.config, folders)}
        for malformed in originals:
            with self.subTest(vdf=malformed.name):
                expected = {path: data + b'"' if path == malformed else data for path, data in originals.items()}
                for path, data in expected.items():
                    path.write_bytes(data)
                self.assertIn("invalid VDF token", self.run_mode("dxmt", expected_status=1))
                for path, data in expected.items():
                    self.assertEqual(path.read_bytes(), data)
                self.assertFalse(self.marker.exists())


    def test_profile_subset_removes_old_blanket_entries(self):
        self.write(CONFIG % USER_TOOL)
        # An old guest mapped every eligible Windows game. Its existing marker
        # is the authority for cleaning those entries during the new cutover.
        self.run_mode("dxmt")
        self.marker.write_text('{"mapped":["894020","3564860"],"tool":"proton_10"}\n')
        self.profiles.write_text(json.dumps({"v": 1, "games": {
            "894020": {"gfx": "dxmt"}, "3564860": {"gfx": "vulkan"},
            "883710": {"gfx": "dxmt"}, "270880": {"gfx": "dxmt"},
        }}))
        self.run_mode("dxmt")
        self.assertEqual(self.mapped(), {
            "894020": BOOTSTRAP,
            "883710": {"name": "proton_9", "config": "", "priority": "250"},
        })
        self.assertEqual(json.loads(self.marker.read_text())["mapped"], {"894020": "proton_10"})
        self.profiles.write_text('{"v":1,"games":{}}')
        self.run_mode("dxmt")
        self.assertEqual(set(self.mapped()), {"883710"})
        self.assertFalse(self.marker.exists())

    def test_no_profiles_never_blanket_maps(self):
        self.profiles.unlink()
        self.write(CONFIG % "")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped(), {})

    def test_non_dxmt_boot_never_maps_dxmt_profiles(self):
        self.write(CONFIG % "")
        for cmdline in ("steamac.gfx=vulkan", "xsteamac.gfx=dxmt", 'systemd.run="echo steamac.gfx=dxmt not-a-flag"'):
            with self.subTest(cmdline=cmdline):
                self.apply(cmdline)
                self.assertEqual(self.mapped(), {})

    def test_steam_start_snapshot_wins_over_new_host_edit(self):
        self.write(CONFIG % "")
        snapshot = Path(self.env["XDG_RUNTIME_DIR"]) / "steamac/game-profiles.json"
        snapshot.parent.mkdir(parents=True)
        snapshot.write_text('{"v":1,"games":{"3564860":{"gfx":"dxmt"}}}')
        self.run_mode("dxmt")
        self.assertEqual(self.mapped(), {"3564860": BOOTSTRAP})

    def thin_tool(self, variant="arm64ec"):
        source = tool_fixture["make_fixture"](self.steam, self.payload, VARIANTS[variant])
        if variant == "arm64ec":
            self.source = source
        root = self.steam / "compatibilitytools.d" / VARIANTS[variant].directory
        tool_builder.install(VARIANTS[variant], source, self.payload, root)
        return root

    def test_native_tool_migrates_our_mappings_and_restores(self):
        self.write(CONFIG % USER_TOOL)
        self.run_mode("dxmt")
        self.thin_tool()
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)
        self.assertEqual(self.mapped()["883710"]["name"], "proton_9")
        self.assertEqual(json.loads(self.marker.read_text())["mapped"]["894020"], NATIVE)
        self.run_mode("vulkan")
        self.assertEqual(set(self.mapped()), {"883710"})

    def test_native_tool_preserves_user_edit_and_falls_back_if_removed(self):
        self.write(CONFIG % "")
        native = self.thin_tool()
        self.run_mode("dxmt")
        own = {"name": "proton_9", "config": "", "priority": "250"}
        self.set_tool("894020", own["name"])
        (native / tool_builder.RECEIPT).unlink()
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"], own)
        self.assertEqual(self.mapped()["3564860"], BOOTSTRAP)

    def test_native_source_removed_falls_back_even_before_builder_runs(self):
        self.write(CONFIG % "")
        self.thin_tool()
        self.run_mode("dxmt")
        shutil.rmtree(self.source)
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"], BOOTSTRAP)

    def test_rejected_update_falls_back_and_normal_rebuild_returns_to_native(self):
        self.write(CONFIG % "")
        tool = self.thin_tool()
        variant = VARIANTS["arm64ec"]
        self.run_mode("dxmt")
        proton = self.source / "proton"
        original = proton.read_text()
        proton.write_text("updated Proton with unsupported directory lookup")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"], BOOTSTRAP)
        with self.assertRaises(ValueError):
            tool_builder.install(variant, self.source, self.payload, tool)
        self.assertFalse(tool.exists())
        proton.write_text(original)
        (self.source / "version").write_text("new supported version")
        tool_builder.install(variant, self.source, self.payload, tool)
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)
        # A supported update is unavailable until its receipt is rebuilt too.
        (self.source / "version").write_text("another supported version")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"], BOOTSTRAP)
        tool_builder.install(variant, self.source, self.payload, tool)
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)

    def test_dangling_native_key_link_falls_back(self):
        self.write(CONFIG % "")
        tool = self.thin_tool()
        self.run_mode("dxmt")
        (tool / "tool/proton").unlink()
        (tool / "tool/proton").symlink_to(self.source / "missing-proton")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"], BOOTSTRAP)

    def test_bootstrap_then_x86_tool_then_native(self):
        self.write(CONFIG % USER_TOOL)
        # no tool and no Proton 10.0: Steam downloads Proton 10.0 for the first run
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"], BOOTSTRAP)
        # the next Steam start: Proton 10.0 is there and steam-dxmt-tool built the x86-64 tool over it
        self.thin_tool("x86_64")
        self.run_mode("dxmt")
        self.assertEqual({a: m["name"] for a, m in self.mapped().items()},
                         {"894020": X86, "3564860": X86, "883710": "proton_9"})
        self.assertEqual(json.loads(self.marker.read_text())["mapped"]["894020"], X86)
        # the native tool wins once it is there
        self.thin_tool("arm64ec")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)
        self.run_mode("vulkan")
        self.assertEqual(set(self.mapped()), {"883710"})

    def test_eac_game_takes_the_x86_tool_never_arm64ec(self):
        apps = {**APPS, "438100": ("Game", "windows")}
        (self.steam / "appcache/appinfo.vdf").write_bytes(appinfo_v29(apps))
        rows = "".join('\t\t\t"%s"\t\t"1"\n' % a for a in apps)
        (self.steam / "steamapps/libraryfolders.vdf").write_text(
            '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"/x"\n\t\t"apps"\n\t\t{\n' + rows + '\t\t}\n\t}\n}\n')
        self.profiles.write_text(json.dumps({"v": 1, "games": {a: {"gfx": "dxmt"} for a in apps}}))
        self.write(CONFIG % USER_TOOL)
        # only the ARM64EC tool: other games take it, VRChat goes to Proton 10.0 so the x86-64 tool can be built
        self.thin_tool("arm64ec")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)
        self.assertEqual(self.mapped()["438100"], BOOTSTRAP)
        # with the x86-64 tool too, VRChat takes that one and the marker remembers it
        self.thin_tool("x86_64")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)
        self.assertEqual(self.mapped()["438100"]["name"], X86)
        self.assertEqual(json.loads(self.marker.read_text())["mapped"]["438100"], X86)
        # an old marker that mapped VRChat to the ARM64EC tool moves it to the x86-64 tool
        self.write(self.config.read_text().replace('"' + X86 + '"', '"' + NATIVE + '"'))
        self.marker.write_text(json.dumps({"mapped": ["3564860", "438100", "894020"], "tool": NATIVE}))
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["438100"]["name"], X86)
        # the marker that listed VRChat as an exception to that tool
        self.marker.write_text(json.dumps({"mapped": ["3564860", "438100", "894020"], "tool": NATIVE, "tools": {"438100": X86}}))
        self.run_mode("dxmt")
        self.assertEqual({a: m["name"] for a, m in self.mapped().items()},
                         {"3564860": NATIVE, "438100": X86, "894020": NATIVE, "883710": "proton_9"})
        self.run_mode("vulkan")
        self.assertEqual(set(self.mapped()), {"883710"})

    def test_never_stock_proton_10_once_it_is_installed(self):
        # Proton 10.0 is installed but its x86-64 tool is unavailable (rejected, or an update in use):
        # DXMT games go back to Steam's default tool instead of a stock Proton with DXVK
        self.write(CONFIG % "")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"], BOOTSTRAP)
        tool = self.thin_tool("x86_64")
        shutil.rmtree(tool)
        self.assertIn("no DXMT compatibility tool", self.run_mode("dxmt"))
        self.assertEqual(self.mapped(), {})
        self.assertFalse(self.marker.exists())

    def test_global_default_and_overrides_reconcile_both_tools(self):
        self.write(CONFIG % "")
        self.gptk_fixture()
        self.profiles.write_text(json.dumps({"v": 1, "gfx": "dxmt", "games": {
            "894020": {"gfx": "gptk"}, "3564860": {"gfx": "vulkan"}, "883710": {"env": "FOO=1"},
            "12120": {"gfx": "gptk"}, "3127680": {"gfx": "gptk"},
        }}))
        self.apply(BOTH)
        self.assertEqual(self.mapped(), {"883710": BOOTSTRAP})  # An unavailable override does not inherit DXMT.
        self.stage_gptk()
        self.apply(BOTH)
        self.assertEqual({a: m["name"] for a, m in self.mapped().items()}, {"883710": "proton_10", "894020": GPTK})

        # In a single start: migrate the inherited entry, remove the Vulkan override,
        # and add a newly requested DXMT mapping.
        self.profiles.write_text(json.dumps({"v": 1, "gfx": "gptk", "games": {
            "894020": {"gfx": "vulkan"}, "3564860": {"gfx": "dxmt"},
        }}))
        self.apply(BOTH)
        self.assertEqual({a: m["name"] for a, m in self.mapped().items()}, {"883710": GPTK, "3564860": "proton_10"})
        self.set_tool("883710", "proton_9")
        self.profiles.write_text('{"v":1,"games":{}}')
        self.apply(BOTH)
        self.assertEqual({a: m["name"] for a, m in self.mapped().items()}, {"883710": "proton_9"})

    def test_does_not_touch_wildcard_or_nonstandard_user_entries(self):
        user = USER_TOOL.replace('"883710"', '"0"') + '\n'
        user = user.replace('\n\t\t\t\t}\n', '\n\t\t\t\t\t"894020" { }\n\t\t\t\t}\n', 1)
        self.write(CONFIG % user)
        self.profiles.write_text('{"v":1,"gfx":"dxmt","games":{}}')
        self.apply(DXMT_BOOT)
        self.assertEqual(self.mapped()["894020"], {})
        self.assertEqual(self.mapped()["0"]["name"], "proton_9")
        self.assertEqual(self.mapped()["883710"], BOOTSTRAP)
        self.apply("")
        self.assertIn('"894020" { }', self.config.read_text())
        self.assertEqual(self.mapped()["0"]["name"], "proton_9")

    def test_gptk_requires_authorization_and_a_successful_current_boot_stage(self):
        self.write(CONFIG % "")
        self.gptk_fixture()
        self.profiles.write_text('{"v":1,"gfx":"gptk","games":{"3564860":{"gfx":"dxmt"}}}')
        self.apply(BOTH)  # Not yet staged: GPTK does not fall back to DXMT.
        self.assertEqual(self.mapped(), {"3564860": BOOTSTRAP})

        self.stage_gptk()
        self.apply(DXMT_BOOT + ' systemd.run="echo steamac.gptk=1 never"')
        self.assertEqual(self.mapped(), {"3564860": BOOTSTRAP})
        self.apply(BOTH)
        self.assertEqual({a: m["name"] for a, m in self.mapped().items()},
                         {"3564860": "proton_10", "894020": GPTK, "883710": GPTK})
        self.boot_id.write_text(str(uuid.uuid4()))
        self.apply(BOTH)
        self.assertEqual(self.mapped(), {"3564860": BOOTSTRAP})

        self.stage_gptk()
        self.apply(GPTK_BOOT)
        (self.neptune / "aarch64-unix/nptunix.so").unlink()
        self.stage_gptk(expected_status=1)
        self.apply(BOTH)
        self.assertEqual(self.mapped(), {"3564860": BOOTSTRAP})

    def test_x86_dxmt_tool_is_not_mapped_after_payload_changes_until_rebuilt(self):
        self.write(CONFIG % "")
        tool = self.thin_tool("x86_64")
        self.apply(DXMT_BOOT)
        self.assertEqual(self.mapped()["894020"]["name"], X86)
        payload = self.payload / "x86_64-windows/dxgi.dll"
        payload.write_bytes(payload.read_bytes() + b"update")
        self.apply(DXMT_BOOT)
        self.assertEqual(self.mapped(), {})
        tool_builder.install(VARIANTS["x86_64"], self.steam / "steamapps/common/Proton 10.0", self.payload, tool)
        self.apply(DXMT_BOOT)
        self.assertEqual(self.mapped()["894020"]["name"], X86)

    def test_no_x86_payload_no_bootstrap(self):
        self.write(CONFIG % "")
        shutil.rmtree(self.payload / "x86_64-unix")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped(), {})
        self.thin_tool("arm64ec")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)

    def _setup_apps(self, apps, extra_library=None, profiles=None):
        (self.steam / "appcache/appinfo.vdf").write_bytes(appinfo_v29(apps))
        extra_set = set(extra_library[1]) if extra_library else set()
        main_rows = "".join('\t\t\t"%s"\t\t"1"\n' % a for a in apps if a not in extra_set)
        libs = '\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t\t"apps"\n\t\t{\n%s\t\t}\n\t}\n' % (self.steam, main_rows)
        if extra_library:
            extra_path, extra_apps = extra_library
            extra_rows = "".join('\t\t\t"%s"\t\t"1"\n' % a for a in extra_apps)
            libs += '\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t\t"apps"\n\t\t{\n%s\t\t}\n\t}\n' % (extra_path, extra_rows)
        (self.steam / "steamapps/libraryfolders.vdf").write_text('"libraryfolders"\n{\n' + libs + '}\n')
        if profiles is None:
            profiles = {a: {"gfx": "dxmt"} for a in apps}
        self.profiles.write_text(json.dumps({"v": 1, "games": profiles}))

    def test_detected_eac_and_fex_titles_never_take_arm64ec(self):
        share_lib = Path(self.tmp.name) / "ShareLib"
        apps = {
            **APPS,
            "1657090": ("Game", "windows", {"0": {"executable": "start_protected_game.exe"}}),
            "381210": ("Game", "windows"),
            "2221490": ("Game", "windows"),
            "578080": ("Game", "windows"),
            "1245620": ("Game", "windows"),
            "999001": ("Game", "windows"),
        }
        profiles = {a: {"gfx": "dxmt"} for a in apps}
        profiles["999001"] = {"gfx": "dxmt", "env": "PROTON_EAC_RUNTIME=/eac/runtime"}
        self._setup_apps(apps, extra_library=(share_lib, ("381210",)), profiles=profiles)

        # 381210: EasyAntiCheat directory inside a secondary library's installdir
        (share_lib / "steamapps/common/DBD/EasyAntiCheat").mkdir(parents=True)
        (share_lib / "steamapps/appmanifest_381210.acf").write_text(
            '"AppState"\n{\n\t"appid"\t\t"381210"\n\t"installdir"\t\t"DBD"\n}\n')
        # 1245620: nested subdirectory marker (e.g. Game/start_protected_game.exe)
        (self.steam / "steamapps/common/Elden/Game").mkdir(parents=True)
        (self.steam / "steamapps/common/Elden/Game/start_protected_game.exe").write_bytes(b"")
        (self.steam / "steamapps/appmanifest_1245620.acf").write_text(
            '"AppState"\n{\n\t"appid"\t\t"1245620"\n\t"installdir"\t\t"Elden"\n}\n')
        # 2221490: EasyAntiCheat folder already present in compatdata prefix
        (self.steam / "steamapps/compatdata/2221490/pfx/drive_c/users/steamuser/AppData/Roaming/EasyAntiCheat").mkdir(parents=True)
        # 578080: LaunchOptions in localconfig.vdf (with duplicate sibling VDF keys elsewhere in file)
        localcfg = self.steam / "userdata/1/config/localconfig.vdf"
        localcfg.parent.mkdir(parents=True)
        localcfg.write_text(
            '"UserLocalConfigStore"\n{\n\t"Friends"\n\t{\n\t\t"PersonaName"\t\t"a"\n\t\t"PersonaName"\t\t"b"\n\t}\n'
            '\t"Software"\n\t{\n\t\t"Valve"\n\t\t{\n\t\t\t"Steam"\n\t\t\t{\n\t\t\t\t"apps"\n\t\t\t\t{\n'
            '\t\t\t\t\t"578080"\n\t\t\t\t\t{\n\t\t\t\t\t\t"LaunchOptions"\t\t"PROTON_BATTLEYE_RUNTIME=1 %command%"\n\t\t\t\t\t}\n'
            '\t\t\t\t\t"894020"\n\t\t\t\t\t{\n\t\t\t\t\t\t"LaunchOptions"\t\t"FEX_NEEDSSECCOMP=0 %command%"\n\t\t\t\t\t}\n'
            '\t\t\t\t}\n\t\t\t}\n\t\t}\n\t}\n}\n')

        self.write(CONFIG % USER_TOOL)
        self.thin_tool("arm64ec")
        self.run_mode("dxmt")
        mapped = self.mapped()
        self.assertEqual(mapped["894020"]["name"], NATIVE)
        self.assertEqual(mapped["3564860"]["name"], NATIVE)
        eac_apps = ("1657090", "381210", "2221490", "578080", "1245620", "999001")
        for appid in eac_apps:
            self.assertEqual(mapped[appid], BOOTSTRAP, appid)

        self.thin_tool("x86_64")
        self.run_mode("dxmt")
        mapped = self.mapped()
        self.assertEqual(mapped["894020"]["name"], NATIVE)
        for appid in eac_apps:
            self.assertEqual(mapped[appid]["name"], X86, appid)
        recorded = json.loads(self.marker.read_text())["mapped"]
        self.assertEqual({a: recorded[a] for a in eac_apps}, {a: X86 for a in eac_apps})
        self.run_mode("vulkan")
        self.assertEqual(set(self.mapped()), {"883710"})

    def test_anticheat_games_follow_the_default_engine_but_never_take_gptk(self):
        apps = {**APPS, "438100": ("Game", "windows")}
        self._setup_apps(apps)
        self.write(CONFIG % USER_TOOL)
        self.gptk_fixture()
        self.stage_gptk()
        self.thin_tool("arm64ec")
        self.thin_tool("x86_64")
        self.profiles.write_text('{"v":1,"gfx":"gptk","games":{}}')
        self.assertIn("GPTK cannot run anti-cheat games; leaving 438100", self.apply(BOTH))
        self.assertEqual(self.mapped()["894020"]["name"], GPTK)
        self.assertNotIn("438100", self.mapped())
        self.profiles.write_text('{"v":1,"gfx":"dxmt","games":{}}')
        self.apply(BOTH)
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)
        self.assertEqual(self.mapped()["438100"]["name"], X86)

    def test_missing_x86_tool_leaves_x86_only_unmapped_while_arm64ec_works(self):
        apps = {**APPS, "438100": ("Game", "windows"), "381210": ("Game", "windows")}
        self._setup_apps(apps)
        (self.steam / "steamapps/common/DBD/EasyAntiCheat").mkdir(parents=True)
        (self.steam / "steamapps/appmanifest_381210.acf").write_text(
            '"AppState"\n{\n\t"appid"\t\t"381210"\n\t"installdir"\t\t"DBD"\n}\n')
        self.write(CONFIG % USER_TOOL)
        self.thin_tool("arm64ec")
        x86_tool = self.thin_tool("x86_64")
        shutil.rmtree(x86_tool)  # Proton 10.0 exists, x86-64 thin tool missing
        stderr = self.run_mode("dxmt")
        self.assertIn("no x86-64 DXMT compatibility tool", stderr)
        mapped = self.mapped()
        self.assertEqual(mapped["894020"]["name"], NATIVE)
        self.assertNotIn("438100", mapped)
        self.assertNotIn("381210", mapped)

    def test_fex_eac_cmdline_off_still_keeps_eac_games_off_arm64ec(self):
        apps = {**APPS, "438100": ("Game", "windows"), "381210": ("Game", "windows")}
        self._setup_apps(apps)
        (self.steam / "steamapps/common/DBD/EasyAntiCheat").mkdir(parents=True)
        (self.steam / "steamapps/appmanifest_381210.acf").write_text(
            '"AppState"\n{\n\t"appid"\t\t"381210"\n\t"installdir"\t\t"DBD"\n}\n')
        cmdline = Path(self.tmp.name) / "cmdline"
        cmdline.write_text("steamac.fex_eac=0 steamac.gfx=dxmt\n")
        self.env["STEAMAC_CMDLINE"] = str(cmdline)
        self.write(CONFIG % USER_TOOL)
        self.thin_tool("arm64ec")
        self.thin_tool("x86_64")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["894020"]["name"], NATIVE)
        self.assertEqual(self.mapped()["438100"]["name"], X86)
        self.assertEqual(self.mapped()["381210"]["name"], X86)
        cmdline.write_text("steamac.fex_eac=1 steamac.gfx=dxmt\n")
        self.run_mode("dxmt")
        self.assertEqual(self.mapped()["438100"]["name"], X86)
        self.assertEqual(self.mapped()["381210"]["name"], X86)



    def test_utf16_appinfo_wstr_and_deep_ue_anticheat_and_closing_brace_vdf(self):
        self.config.parent.mkdir(parents=True, exist_ok=True)
        self.config.write_text(CONFIG % "")
        # Binary KeyValues 0x05 WSTRING in appinfo
        table = ["appinfo", "common", "name", "type", "oslist", "wstr"]
        body = b"\x00" + struct.pack("<I", 0) + (
            b"\x00" + struct.pack("<I", 1) +
            b"\x05" + struct.pack("<I", 5) + "hi".encode("utf-16-le") + b"\x00\x00" +
            b"\x01" + struct.pack("<I", 3) + b"Game\0" +
            b"\x01" + struct.pack("<I", 4) + b"windows\0" +
            b"\x08"
        ) + b"\x08\x08"
        entry = struct.pack("<IIQ", 2, 0, 0) + b"\0" * 20 + struct.pack("<I", 1) + b"\0" * 20 + body
        raw = struct.pack("<II", 555111, len(entry)) + entry + struct.pack("<I", 0)
        strings = struct.pack("<I", len(table)) + b"".join(x.encode() + b"\0" for x in table)
        (self.steam / "appcache/appinfo.vdf").write_bytes(
            struct.pack("<IIq", 0x07564429, 1, 16 + len(raw)) + raw + strings
        )
        kv = compat.read_appinfo(self.steam / "appcache/appinfo.vdf", {"555111"})["555111"]
        self.assertEqual(kv["appinfo"]["common"]["wstr"], "hi")
        # Depth-3 Unreal Engine Anti-Cheat dir + localconfig val=="}" handling
        (self.steam / "steamapps/appmanifest_555111.acf").write_text('"AppState" { "installdir" "UEGame" }')
        (self.steam / "steamapps/common/UEGame/Binaries/Win64/EasyAntiCheat").mkdir(parents=True)
        acc = self.steam / "userdata/1/config/localconfig.vdf"
        acc.parent.mkdir(parents=True)
        acc.write_text('"UserLocalConfigStore" { "Software" { "Valve" { "Steam" { "apps" { "555111" { "EmptyKey" } "777" { "LaunchOptions" "FOO=1 %command%" } } } } } }')
        self.assertEqual(compat._launch_options(self.steam, {"777"})["777"], ["FOO=1 %command%"])
        self.assertTrue(compat._has_anticheat_install(self.steam, [self.steam], "555111"))


if __name__ == "__main__":
    unittest.main()
