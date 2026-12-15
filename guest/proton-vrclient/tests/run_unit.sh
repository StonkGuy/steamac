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
# 1. Extract vrclient_x64/dxmt-interop.h and vrclient_x64/dxmt-copy-ring.h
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

# 2. Extract vrcompositor_manual.c DXMT wiring from 0001 + 0002 patches so tests execute the real glue
p1 = patches[0].read_text()
p2 = patches[1].read_text()
def get_file_diff(patch_txt, name):
    for chunk in re.split(r'(?=^diff --git )', patch_txt, flags=re.M):
        if f"b/{name}" in chunk:
            return chunk
    raise RuntimeError(f"missing {name}")

v1 = get_file_diff(p1, "vrclient_x64/vrcompositor_manual.c")
v2 = get_file_diff(p2, "vrclient_x64/vrcompositor_manual.c")

def extract_hunk_lines(diff_txt, idx):
    hunks = re.split(r'(?=^@@ )', diff_txt, flags=re.M)[1:]
    return [l for l in hunks[idx].splitlines()[1:] if not l.startswith('\\')]

# Reconstruct pre-0002 DXMT skeleton from 0001 and apply 0002's exact hunks 1..5
h1_load = [l[1:] if l else "" for l in extract_hunk_lines(v1, 2) if not l.startswith('-')]
h1_disp = [l[1:] if l else "" for l in extract_hunk_lines(v1, 3) if not l.startswith('-')]
h2_1 = extract_hunk_lines(v2, 1)
h2_2 = extract_hunk_lines(v2, 2)
h2_3 = extract_hunk_lines(v2, 3)
h2_4 = extract_hunk_lines(v2, 4)
h2_5 = extract_hunk_lines(v2, 5)
h2_6 = extract_hunk_lines(v2, 6)

h2_1_end = next(i for i, l in enumerate(h2_1) if "static void dxvk_transition" in l)
h2_1_trim = h2_1[:h2_1_end]

src_pre = (
    "struct submit_state {\n"
    "    union { w_Texture_t texture; w_VRTextureWithPose_t texture_with_pose; } texture;\n"
    "    ID3D12DXVKInteropDevice *d3d12_device;\n"
    "    ID3D12DXVKInteropDevice2 *d3d12_device2;\n"
    "    ID3D12CommandQueue *d3d12_queue;\n"
    "    struct svr_metal_texture mtdata;\n"
    "};\n\n"
    "static const w_Texture_t *load_compositor_texture_dxvk( uint32_t eye, const w_Texture_t *texture, uint32_t *flags, struct submit_state *state, uint32_t array_index ) {\n"
    "    (void)eye; (void)flags; (void)array_index;\n"
    "    state->texture.texture = *texture;\n"
    + "\n".join(h1_load[:-4]) + "\n\n"
    "static void free_compositor_texture_dxvk( struct submit_state *state ) { (void)state; }\n"
    "static void free_compositor_texture_d3d12( struct submit_state *state ) { (void)state; }\n"
    "static const w_Texture_t *load_compositor_texture_d3d12( uint32_t eye, const w_Texture_t *texture, uint32_t *flags, struct submit_state *state, uint32_t array_index ) { (void)eye; (void)flags; (void)state; (void)array_index; return texture; }\n\n"
    "static const w_Texture_t *load_compositor_texture( uint32_t eye, const w_Texture_t *texture, uint32_t *flags,\n"
    "                                                   struct submit_state *state, uint32_t array_index )\n{\n"
    + "\n".join(h1_disp) + "\n"
    "    }\n"
    "}\n\n"
    "static void free_compositor_texture( uint32_t type, struct submit_state *state )\n{\n"
    "    if (type == TextureType_DirectX) free_compositor_texture_dxvk( state );\n"
    "    else if (type == TextureType_DirectX12) free_compositor_texture_d3d12( state );\n"
    "}\n"
)

def apply_hunk(text, hunk_lines):
    old = [l[1:] if l else "" for l in hunk_lines if not l.startswith('+')]
    new = [l[1:] if l else "" for l in hunk_lines if not l.startswith('-')]
    old_s, new_s = "\n".join(old), "\n".join(new)
    if old_s not in text:
        raise RuntimeError(f"hunk did not match:\n{old_s}")
    return text.replace(old_s, new_s, 1)

src_post = apply_hunk(src_pre, h2_1_trim)
src_post = apply_hunk(src_post, h2_2)
src_post = apply_hunk(src_post, h2_3)
src_post = apply_hunk(src_post, h2_4[3:])
src_post = apply_hunk(src_post, h2_5)
src_post = apply_hunk(src_post, h2_6[3:])
(out / "vrclient_x64/vrcompositor_manual_dxmt.h").write_text(src_post + "\n")
PY

mkdir -p "$tmp/mock_inc"
: > "$tmp/mock_inc/unknwn.h"

# Strict Wine/C90 declaration-after-statement checks across host cc, clang, and mingw-w64 (x86_64 + i686)
for std in gnu90 gnu11; do
    cc -O2 -std="$std" -Wall -Wextra -Wdeclaration-after-statement -Werror \
        -DTEST_VRCOMPOSITOR_DXMT_GLUE=1 -I"$tmp/vrclient_x64" -I"$tmp/mock_inc" \
        "$here/vrclient_copy_ring_test.c" -lpthread -lm -o "$tmp/vrclient_copy_ring_test_$std"
    "$tmp/vrclient_copy_ring_test_$std"
    if command -v clang >/dev/null 2>&1; then
        clang -O2 -std="$std" -Wall -Wextra -Wdeclaration-after-statement -Werror \
            -DTEST_VRCOMPOSITOR_DXMT_GLUE=1 -I"$tmp/vrclient_x64" -I"$tmp/mock_inc" \
            -c "$here/vrclient_copy_ring_test.c" -o "$tmp/vrclient_copy_ring_test_clang_$std.o"
    fi
done

for mingw in x86_64-w64-mingw32-gcc i686-w64-mingw32-gcc; do
    if command -v "$mingw" >/dev/null 2>&1; then
        for std in gnu90 gnu11; do
            "$mingw" -O2 -std="$std" -Wall -Wextra -Wdeclaration-after-statement -Werror \
                -DTEST_VRCOMPOSITOR_DXMT_GLUE=1 -I"$tmp/vrclient_x64" \
                "$here/vrclient_copy_ring_test.c" -lm -o "$tmp/vrclient_copy_ring_test_${mingw}_${std}.exe"
            "$mingw" -O2 -std="$std" -Wall -Wextra -Wno-unused-parameter -Wdeclaration-after-statement -Werror \
                -c "$here/vrclient_dxmt_test.c" -o "$tmp/vrclient_dxmt_test_${mingw}_${std}.o"
        done
        echo "$mingw compile check (gnu90+gnu11 -Werror=declaration-after-statement, copy_ring+glue+dxmt_test): OK"
    fi
done
