#!/usr/bin/env python3
"""Inject Phase 2 GowShell into DuoKit assets before convert.sh runs.

Usage: apply_shell.py <assets_dir> <repo_root>
- Forces stage Widescreen=true so package_ipa.py passes --widescreen
  (16:9 game picture; it was false, giving 4:3 + big black bars).
- Patches assets/duokit/convert.sh: after apply_duokit.py, copy
  shell/GowShell.mm into the recomp tree and add it to ps2run sources
  (after host/duokit.cpp so its constructor wraps DuoKit's), link
  CoreText + UniformTypeIdentifiers, and patch the present paths to
  native fullscreen fill (no black bars on a 19.5:9 phone):
  PCSX2 renderer AspectRatioType::Stretch (whole window) and the
  classic GPU blit viewport = full surface instead of aspect-fit.
Idempotent; fails loud if anchors moved.
"""
import pathlib, plistlib, sys

assets, repo = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
convert = assets / "duokit" / "convert.sh"
shell = repo / "shell" / "GowShell.mm"
assert shell.is_file(), f"missing {shell}"

stage_plist = assets / "stage" / "game.plist"
if stage_plist.is_file():
    meta = plistlib.load(open(stage_plist, "rb"))
    if meta.get("Widescreen") is not True:
        meta["Widescreen"] = True
        plistlib.dump(meta, open(stage_plist, "wb"))
        print("stage/game.plist: Widescreen=true (native fullscreen, no black bars)")
    else:
        print("stage/game.plist: Widescreen already true")

t = convert.read_text()
anchor = 'python3 -I "$TOOLS/apply_duokit.py" "$REPO" || fail "Couldn\'t add the DuoKit launcher\'s hooks"\n'
assert t.count(anchor) == 1, "apply_duokit anchor moved"
inject = ""
if "GowShell" not in t:
    inject += f'''# Phase 2 custom shell (GodOfWar-iOS repo)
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
elif "GOW_SHELL_REFRESH" not in t:
    # Refresh the shell copy so launcher fixes land without a clean tree.
    inject += f'''# GOW_SHELL_REFRESH
cp "{shell}" "$REPO/host/gowshell.mm" || fail "Couldn't copy GowShell"
grep -q "GOD OF WAR" "$REPO/host/gowshell.mm" || fail "GowShell copy bad"
'''
if "GOW_FULLSCREEN_FILL" not in t:
    inject += '''# GOW_FULLSCREEN_FILL: native fullscreen, fill the whole screen, no black bars.
# PCSX2 present: AspectRatioType::Stretch = target aspect = window aspect.
# Classic GPU present: blit viewport = full surface, not aspect-fit.
python3 - "$REPO" <<'PYEOF'
import pathlib, re, sys
repo = pathlib.Path(sys.argv[1])
wire = repo / "runtime/src/gs/pcsx2/wire.cpp"
t = wire.read_text()
old1 = "EmuConfig.GS.AspectRatio = options.widescreen ? AspectRatioType::R16_9 : AspectRatioType::R4_3;"
new1 = ("EmuConfig.GS.AspectRatio = AspectRatioType::Stretch; // GOW_FULLSCREEN_FILL: fill screen, no black bars\\n"
        "\\tEmuConfig.GS.IntegerScaling = false; EmuConfig.GS.PCRTCOverscan = false; EmuConfig.GS.StretchY = 100.0f;")
old2 = "const AspectRatioType now = wide ? AspectRatioType::R16_9 : AspectRatioType::R4_3;"
new2 = "const AspectRatioType now = AspectRatioType::Stretch; (void)wide; // GOW_FULLSCREEN_FILL"
if "GOW_FULLSCREEN_FILL" not in t:
    assert t.count(old1) == 1, "wire.cpp open aspect anchor moved"
    assert t.count(old2) == 1, "wire.cpp set_widescreen anchor moved"
    wire.write_text(t.replace(old1, new1).replace(old2, new2))
print("wire.cpp: PCSX2 present = Stretch (fullscreen fill)")
gpu = repo / "runtime/src/gs/gpu/gpu.cpp"
t = gpu.read_text()
if "GOW_FULLSCREEN_FILL" not in t:
    pat = re.compile(r"const float aspect = g_options\\.widescreen \\? 16\\.0f / 9\\.0f : 4\\.0f / 3\\.0f;\\n"
                     r"(\\s*)const float vw = std::min\\((\\w+), (\\w+) \\* aspect\\), vh = vw / aspect;")
    t, n = pat.subn(lambda m: f"const float vw = {m.group(2)}, vh = {m.group(3)}; // GOW_FULLSCREEN_FILL: full surface, no black bars", t)
    assert n >= 3, f"gpu.cpp aspect-fit anchors moved (found {n})"
    gpu.write_text(t)
    print(f"gpu.cpp: {n} aspect-fit presents -> fullscreen fill")
else:
    print("gpu.cpp: fullscreen fill already in place")
PYEOF
'''
if inject:
    convert.write_text(t.replace(anchor, anchor + inject))
    print("convert.sh: GowShell + fullscreen-fill injection added")
else:
    print("convert.sh: already injected")
