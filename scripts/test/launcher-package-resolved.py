#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""host/launcher/Package.resolved belongs to the current Package.swift.

SwiftPM rewrites a stale Package.resolved during the build, and guest-artifacts.py then refuses the launcher
("inputs changed during build"). originHash is the SHA-256 of Package.swift. After a change to Package.swift, run
`swift package resolve` in host/launcher and commit both files.
"""
import hashlib
import json
from pathlib import Path
import sys

launcher = Path(__file__).resolve().parents[2] / "host/launcher"
expected = hashlib.sha256((launcher / "Package.swift").read_bytes()).hexdigest()
actual = json.loads((launcher / "Package.resolved").read_text())["originHash"]
if actual != expected:
    sys.exit(f"FAIL Package.resolved is stale: originHash {actual}, Package.swift {expected}; "
             "run `swift package resolve` in host/launcher")
print("ok   Package.resolved matches Package.swift")
