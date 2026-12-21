#!/usr/bin/env python3
"""Inject Phase 2 GowShell into DuoKit assets before convert.sh runs.

Usage: apply_shell.py <assets_dir> <repo_root>
Patches assets/duokit/convert.sh: after apply_duokit.py, copy
shell/GowShell.mm into the recomp tree and add it to ps2run sources
(after host/duokit.cpp so its constructor wraps DuoKit's).
Idempotent; fails loud if anchors moved.
"""
import pathlib, sys

assets, repo = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
convert = assets / "duokit" / "convert.sh"
shell = repo / "shell" / "GowShell.mm"
assert shell.is_file(), f"missing {shell}"
t = convert.read_text()
if "GowShell" in t:
    print("shell already injected"); raise SystemExit
anchor = 'python3 -I "$TOOLS/apply_duokit.py" "$REPO" || fail "Couldn\'t add the DuoKit launcher\'s hooks"\n'
assert t.count(anchor) == 1, "apply_duokit anchor moved"
inject = anchor + f'''# Phase 2 custom shell (GodOfWar-iOS repo)
cp "{shell}" "$REPO/host/gowshell.mm" || fail "Couldn't copy GowShell"
python3 - "$REPO/CMakeLists.txt" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); t = p.read_text()
old = "add_executable(ps2run host/main.cpp host/crash.cpp host/switch_file.cpp host/duokit.cpp)"
assert t.count(old) == 1, "ps2run sources anchor moved"
p.write_text(t.replace(old, old[:-1] + " host/gowshell.mm)"))
print("CMakeLists: host/gowshell.mm added after host/duokit.cpp")
PYEOF
grep -q "GOD OF WAR" "$REPO/host/gowshell.mm" || fail "GowShell copy bad"
python3 - "$REPO/cmake/ios-app.cmake" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); t = p.read_text()
# GowShell uses CTFontManagerRegisterGraphicsFont + UTTypeItem; neither
# framework is in DuoKit's link list, so the iOS link would fail.
if "UniformTypeIdentifiers" not in t:
    old = '"-framework CoreHaptics"'
    assert t.count(old) == 1, "ios-app.cmake framework anchor moved"
    p.write_text(t.replace(old, '"-framework CoreText" "-framework UniformTypeIdentifiers" ' + old))
print("ios-app.cmake: CoreText + UniformTypeIdentifiers linked")
PYEOF
'''
convert.write_text(t.replace(anchor, inject))
print("convert.sh: GowShell injection added")
