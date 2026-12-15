#!/bin/bash
# Unit test for guest/proton-vrclient DXMT copy ring (extracts dxmt-interop.h + dxmt-copy-ring.h
# directly from patches/*.patch, builds natively with cc and syntax-checks with mingw-w64 if present).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
patches_dir=$here/../patches
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/vrclient_x64"
python3 - "$patches_dir" "$tmp" << 'PY'
import pathlib, re, subprocess, sys
patches = sorted(pathlib.Path(sys.argv[1]).glob("*.patch"))
out = pathlib.Path(sys.argv[2])
# Extract vrclient_x64/dxmt-interop.h and vrclient_x64/dxmt-copy-ring.h by applying patch hunks for those files
subprocess.run(["git", "-C", str(out), "init", "-q"], check=True)
for p in patches:
    txt = p.read_text()
    keep = []
    for chunk in re.split(r'(?=^diff --git )', txt, flags=re.M):
        if "b/vrclient_x64/dxmt-interop.h" in chunk or "b/vrclient_x64/dxmt-copy-ring.h" in chunk:
            keep.append(chunk)
    if keep:
        filtered = "".join(keep)
        subprocess.run(["git", "-C", str(out), "apply", "--index"], input=filtered, text=True, check=True)
PY

mkdir -p "$tmp/mock_inc"
: > "$tmp/mock_inc/unknwn.h"
cc -O2 -Wall -Wextra -Werror -I"$tmp/vrclient_x64" -I"$tmp/mock_inc" "$here/vrclient_copy_ring_test.c" -lpthread -lm -o "$tmp/vrclient_copy_ring_test"
"$tmp/vrclient_copy_ring_test"

if command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror -I"$tmp/vrclient_x64" "$here/vrclient_copy_ring_test.c" -lm -o "$tmp/vrclient_copy_ring_test.exe"
    echo "mingw-w64 compile check: OK"
fi
