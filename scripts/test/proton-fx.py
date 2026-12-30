#!/usr/bin/env python3
"""The x64 code guest/proton-fx/proton-fx puts into PE entry stubs. Staging, receipts and removal
need Linux: guest/proton-fx/test/test_filesystem.py."""
import importlib.machinery
import importlib.util
from pathlib import Path
import struct
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "guest/proton-fx/proton-fx"
sys.dont_write_bytecode = True
_loader = importlib.machinery.SourceFileLoader("proton_fx", str(SCRIPT))
_spec = importlib.util.spec_from_loader(_loader.name, _loader)
fx = importlib.util.module_from_spec(_spec)
_loader.exec_module(fx)

TID = bytes.fromhex("404a40b9c0035fd6")
PID = bytes.fromhex("404240b9c0035fd6")
GERR = bytes.fromhex("406a40b9c0035fd6")
SERR = bytes.fromhex("406a00b9c0035fd6")
TLS = bytes.fromhex("1ffc00715f6a00b988000054484e208b")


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
    def patched(self, dll, bodies):
        image = bytearray(make_arm64x_pe(bodies))
        note = dict(fx.PATCHES)[dll](image, dll)
        return bytes(image), note

    def test_core_and_extended_teb_stubs(self):
        k32, note = self.patched("kernel32.dll", [TID, PID, GERR, SERR])
        self.assertEqual(k32[0x200:0x209], bytes.fromhex("658b042548000000c3"))
        self.assertEqual(k32[0x210:0x219], bytes.fromhex("658b042540000000c3"))
        self.assertEqual(k32[0x220:0x229], bytes.fromhex("658b042568000000c3"))
        self.assertEqual(k32[0x230:0x239], bytes.fromhex("65890c2568000000c3"))
        for name in ("GetCurrentThreadId", "GetCurrentProcessId", "GetLastError", "SetLastError"):
            self.assertIn(name, note)

        # TlsGetValue's stub jumps to the padding at 0x200 + 0x40, and the section is grown over it.
        kb, _ = self.patched("kernelbase.dll", [TLS, PID, GERR, SERR])
        self.assertEqual(kb[0x200:0x205], b"\xe9" + struct.pack("<i", 0x240 - 0x205))
        self.assertEqual(kb[0x240:0x243], bytes.fromhex("83f940"))
        self.assertEqual(kb[0x210:0x219], bytes.fromhex("658b042540000000c3"))
        slow = 0x240 + fx.X64_TLS_SLOW_JMP_AT
        self.assertEqual(slow + 5 + struct.unpack_from("<i", kb, slow + 1)[0], 0x1200)
        table = 0x80 + 24 + 0x10
        self.assertGreaterEqual(struct.unpack_from("<I", kb, table + 8)[0], 0x40 + 30)

    def test_missing_or_ambiguous_optional_stubs_are_left_alone(self):
        original = make_arm64x_pe([TID, PID, PID])
        image, note = self.patched("kernel32.dll", [TID, PID, PID])
        self.assertEqual(image[0x210:0x230], original[0x210:0x230])
        self.assertNotIn("GetCurrentProcessId", note)

    def test_missing_core_stub_is_refused(self):
        for dll in ("kernel32.dll", "kernelbase.dll"):
            with self.assertRaises(fx.PatchError):
                self.patched(dll, [bytes.fromhex("deadbeefcafebabe"), PID])

    def test_patched_image_gets_a_new_identity(self):
        # FEX keys its code maps on the PE header.
        image, _ = self.patched("kernel32.dll", [TID])
        self.assertNotEqual(image[0x88:0x8C], make_arm64x_pe([TID])[0x88:0x8C])


if __name__ == "__main__":
    unittest.main()
