#!/usr/bin/env python3
"""Unit tests for guest/proton-fx/proton-fx PE stub patching and safe staging."""
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "guest/proton-fx/proton-fx"


def make_arm64x_pe(stubs_and_bodies):
    """Build a minimal PE image with a 1-page .hexpthk stub table at RVA==raw==0x200 and .text at 0x1200."""
    image = bytearray(b"\x00" * 0x2000)
    pe = 0x80
    struct.pack_into("<I", image, 0x3C, pe)
    image[pe:pe + 4] = b"PE\0\0"
    struct.pack_into("<H", image, pe + 6, 2)     # NumberOfSections
    struct.pack_into("<H", image, pe + 20, 0x10) # SizeOfOptionalHeader
    table = pe + 24 + 0x10

    sec0_raw = 0x200
    sec0_vsize = len(stubs_and_bodies) * 16
    sec0_rsize = 0x1000
    image[table:table + 8] = b".hexpthk"
    struct.pack_into("<IIII", image, table + 8, sec0_vsize, sec0_raw, sec0_rsize, sec0_raw)
    image[sec0_raw:sec0_raw + sec0_rsize] = b"\xcc" * sec0_rsize

    sec1_raw = 0x1200
    image[table + 40:table + 48] = b".text\0\0\0"
    struct.pack_into("<IIII", image, table + 48, 0x800, sec1_raw, 0xE00, sec1_raw)

    body_cursor = sec1_raw
    ffs_head = bytes.fromhex("488bc448895820555de9")
    for idx, ec_body in enumerate(stubs_and_bodies):
        stub_off = sec0_raw + idx * 16
        rel = body_cursor - (stub_off + 14)
        image[stub_off:stub_off + 16] = ffs_head + struct.pack("<i", rel) + b"\xcc\xcc"
        image[body_cursor:body_cursor + len(ec_body)] = ec_body
        body_cursor += (len(ec_body) + 15) & ~15
    return bytes(image)


class ProtonFxTests(unittest.TestCase):
    def _make_stock(self, root, k32_bodies, kb_bodies, bad_link=False):
        stock = root / "stock"
        dll_dir = stock / "files/lib/wine/aarch64-windows"
        dll_dir.mkdir(parents=True, exist_ok=True)
        (stock / "version").write_text("1700000000 experimental-10.0-20261201\n")
        (dll_dir / "kernel32.dll").write_bytes(make_arm64x_pe(k32_bodies))
        (dll_dir / "kernelbase.dll").write_bytes(make_arm64x_pe(kb_bodies))
        if bad_link:
            outside = root / "outside"
            outside.write_text("secret")
            (stock / "escape").symlink_to(outside)
        return stock

    def _run(self, stock, tool, *args):
        env = os.environ.copy()
        env["PROTON_FX_STOCK"] = str(stock)
        env["PROTON_FX_TOOL"] = str(tool)
        return subprocess.run([str(SCRIPT), *args], env=env, capture_output=True, text=True)

    def test_build_patches_core_and_extended_teb_stubs(self):
        tid = bytes.fromhex("404a40b9c0035fd6")
        pid = bytes.fromhex("404240b9c0035fd6")
        gerr = bytes.fromhex("406a40b9c0035fd6")
        serr = bytes.fromhex("406a00b9c0035fd6")
        tls = bytes.fromhex("1ffc00715f6a00b988000054484e208b")
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            stock = self._make_stock(td, [tid, pid, gerr, serr], [tls, pid, gerr, serr])
            tool = td / "compat/proton-exp-arm64-fx"
            res = self._run(stock, tool, "build")
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertTrue((tool / "proton-fx.json").is_file())
            k32 = (tool / "files/lib/wine/aarch64-windows/kernel32.dll").read_bytes()
            kb = (tool / "files/lib/wine/aarch64-windows/kernelbase.dll").read_bytes()
            self.assertEqual(k32[0x200:0x209], bytes.fromhex("658b042548000000c3"))
            self.assertEqual(k32[0x210:0x219], bytes.fromhex("658b042540000000c3"))
            self.assertEqual(k32[0x220:0x229], bytes.fromhex("658b042568000000c3"))
            self.assertEqual(k32[0x230:0x239], bytes.fromhex("65890c2568000000c3"))
            # TlsGetValue stub jumps to cave at 0x200 + (0x40 rounded up = 0x40) = 0x240, VirtualSize grown.
            self.assertEqual(kb[0x200], 0xE9)
            self.assertEqual(kb[0x240:0x243], bytes.fromhex("83f940"))
            pe = struct.unpack_from("<I", kb, 0x3C)[0]
            table = pe + 24 + struct.unpack_from("<H", kb, pe + 20)[0]
            vsize = struct.unpack_from("<I", kb, table + 8)[0]
            self.assertGreaterEqual(vsize, 0x40 + 30)

            st = self._run(stock, tool, "status")
            self.assertEqual(st.returncode, 0)
            self.assertIn("[current]", st.stdout)
            rm = self._run(stock, tool, "remove")
            self.assertEqual(rm.returncode, 0, rm.stderr)
            self.assertFalse(tool.exists())

    def test_refuses_remove_and_overwrite_without_receipt(self):
        tid = bytes.fromhex("404a40b9c0035fd6")
        tls = bytes.fromhex("1ffc00715f6a00b988000054484e208b")
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            stock = self._make_stock(td, [tid], [tls])
            tool = td / "unowned"
            tool.mkdir()
            marker = tool / "keep.txt"
            marker.write_text("user data")
            rm = self._run(stock, tool, "remove")
            self.assertNotEqual(rm.returncode, 0)
            self.assertIn("receipt", rm.stderr)
            self.assertTrue(marker.exists())
            bd = self._run(stock, tool, "build")
            self.assertNotEqual(bd.returncode, 0)
            self.assertIn("receipt", bd.stderr)
            self.assertTrue(marker.exists())

    def test_refuses_missing_core_stub_and_escaping_symlink(self):
        tid = bytes.fromhex("404a40b9c0035fd6")
        tls = bytes.fromhex("1ffc00715f6a00b988000054484e208b")
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            stock = self._make_stock(td, [bytes.fromhex("deadbeefcafebabe")], [tls])
            tool = td / "compat/proton-exp-arm64-fx"
            bd = self._run(stock, tool, "build")
            self.assertNotEqual(bd.returncode, 0)
            self.assertFalse(tool.exists())

            stock2 = self._make_stock(td, [tid], [tls], bad_link=True)
            bd2 = self._run(stock2, tool, "build")
            self.assertNotEqual(bd2.returncode, 0)
            self.assertIn("links outside", bd2.stderr)
            self.assertFalse(tool.exists())


if __name__ == "__main__":
    unittest.main()
