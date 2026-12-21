#!/usr/bin/env python3
"""Patch DuoKit convert.sh for iPhone 14 (A15) + pin upstream to the
Linux-preview-verified commit. Idempotent; fails loud if text moved."""
import pathlib, sys
p = pathlib.Path(sys.argv[1])
t = p.read_text()
def rep(old, new):
    global t
    if new in t: return
    assert t.count(old) == 1, f"expected once: {old!r} found {t.count(old)}"
    t = t.replace(old, new)
# A15 (iPhone 14) instead of A17-only codegen. IOS_MIN stays 26.0:
# DuoKit uses iOS 26 frame processors; user device is iOS 27.
rep("CPU=apple-a17", "CPU=apple-a15")
# Pin ps2-native-recomp to commit verified in Linux GoW preview.
rep('git clone --recursive https://github.com/exoteric33/ps2-native-recomp.git "$REPO" || fail "Couldn\'t download ps2-native-recomp"',
    'git clone --recursive https://github.com/exoteric33/ps2-native-recomp.git "$REPO" || fail "Couldn\'t download ps2-native-recomp"\n'
    '    git -C "$REPO" checkout --quiet 265be956 || fail "Couldn\'t pin ps2-native-recomp"')
p.write_text(t)
print("patched convert.sh: CPU=apple-a15, upstream pinned 265be956")
