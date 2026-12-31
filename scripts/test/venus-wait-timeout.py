#!/usr/bin/env python3
"""Check the timeouts that guest/mesa/patches/0902 gives to fence and semaphore waits in Venus.

The function is taken from the patch and compiled against a small stand-in for Mesa.
Needs a C compiler (CC, default cc).

Run with: python3 scripts/test/venus-wait-timeout.py
"""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

PATCH = next((Path(__file__).resolve().parents[2] / "guest/mesa/patches").glob("0902-*.patch"))

STAND_IN = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define MAX2(a, b) ((a) > (b) ? (a) : (b))
struct vn_instance { struct { struct { int min_long_wait_timeout; } performance; } drirc; };
"""

MAIN = r"""
int main(int argc, char **argv)
{
   const struct vn_instance instance = { { { atoi(argv[1]) } } };
   printf("%llu\n", (unsigned long long)vn_sync_wait_timeout(&instance, strtoull(argv[2], NULL, 10)));
   return 0;
}
"""

MS = 1_000_000
S = 1000 * MS
FOREVER = 2**64 - 1


class WaitTimeout(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.folder.cleanup)
        cls.patch = PATCH.read_text()
        added = "\n".join(line[1:] for line in cls.patch.splitlines() if line[:1] in ("+", " "))
        start = added.index("#define VN_LONG_WAIT_NS")
        function = added[start:added.index("VKAPI_ATTR", start)]
        source = Path(cls.folder.name, "wait.c")
        source.write_text(STAND_IN + function + MAIN)
        cls.program = str(Path(cls.folder.name, "wait"))
        subprocess.run([os.environ.get("CC", "cc"), "-std=gnu11", "-o", cls.program, str(source)],
                       check=True)
        cls.default = int(re.search(r'DrircInt\("venus_min_long_wait_timeout", (\d+),', added)[1])

    def wait(self, timeout, option=None):
        option = self.default if option is None else option
        run = subprocess.run([self.program, str(option), str(timeout)], capture_output=True,
                             text=True, check=True)
        return int(run.stdout)

    def test_the_hang_check_of_dxvk_gets_more_time(self):
        self.assertEqual(self.wait(5 * S), 60 * S)

    def test_short_waits_are_unchanged(self):
        for timeout in (0, 1, 16 * MS, S, 5 * S - 1):
            with self.subTest(timeout=timeout):
                self.assertEqual(self.wait(timeout), timeout)

    def test_longer_and_endless_waits_are_unchanged(self):
        for timeout in (60 * S, 90 * S, FOREVER):
            with self.subTest(timeout=timeout):
                self.assertEqual(self.wait(timeout), timeout)

    def test_the_option_turns_it_off(self):
        self.assertEqual(self.wait(5 * S, option=0), 5 * S)

    def test_the_largest_option_value_does_not_overflow(self):
        self.assertEqual(self.wait(5 * S, option=3600), 3600 * S)

    def test_fence_and_semaphore_waits_use_it(self):
        self.assertEqual(self.patch.count("+   timeout = vn_sync_wait_timeout(dev->instance, timeout);"), 2)


if __name__ == "__main__":
    unittest.main()
