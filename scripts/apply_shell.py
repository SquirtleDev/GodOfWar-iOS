#!/usr/bin/env python3
"""Inject Phase 2 GowShell into DuoKit assets before convert.sh runs.

Usage: apply_shell.py <assets_dir> <repo_root>
- Forces stage Widescreen=true so package_ipa.py passes --widescreen.
- Copies patches/SCUS-97399_D6385328.pnach into the converter and adds
  it to the port.sh call: Hor+ FOV expansion (PCSX2 patch by
  nemesis2000 & CRASHARKI, adapted) to the iPhone 14 native aspect
  852x393. Native fullscreen fills the screen by showing more on the
  sides, never by stretching. The old stretch-to-fill present patch
  is gone.
- Patches assets/duokit/convert.sh: after apply_duokit.py, copy
  shell/GowShell.mm into the recomp tree and add it to ps2run sources
  (after host/duokit.cpp so its constructor wraps DuoKit's), link
  CoreText + UniformTypeIdentifiers, and inject the aspect-mode
  engine patches (Settings selector Native / 16:9 / 4:3 / Stretch,
  read from Documents/gow-aspect.txt which the shell writes):
  system.cpp writes the game's aspect floats + widescreen flag for
  the chosen mode every frame, wire.cpp (PCSX2 present) and gpu.cpp
  (classic present) fit that aspect with no stretch except in
  Stretch mode. Native uses PCSX2's custom aspect ratio.
Idempotent; fails loud if anchors moved.
"""
import pathlib, plistlib, shutil, sys

assets, repo = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
convert = assets / "duokit" / "convert.sh"
shell = repo / "shell" / "GowShell.mm"
pnach = repo / "patches" / "SCUS-97399_D6385328.pnach"
assert shell.is_file(), f"missing {shell}"
assert pnach.is_file(), f"missing {pnach}"

stage_plist = assets / "stage" / "game.plist"
if stage_plist.is_file():
    meta = plistlib.load(open(stage_plist, "rb"))
    if meta.get("Widescreen") is not True:
        meta["Widescreen"] = True
        plistlib.dump(meta, open(stage_plist, "wb"))
        print("stage/game.plist: Widescreen=true (Hor+ native fullscreen)")
    else:
        print("stage/game.plist: Widescreen already true")

# Hor+ patch travels with the converter; port.sh applies it while
# translating so the rewritten projection code is compiled in, and
# package_ipa.py ships patches.txt for the run-time words.
shutil.copy2(pnach, assets / "duokit" / "gow-native-fullscreen.pnach")
print("duokit/gow-native-fullscreen.pnach: copied")

t = convert.read_text()
port_old = 'port=(scripts/port.sh "$NAME" "${ISO:-$GAME/disc.iso}" --native-only)'
port_new = ('port=(scripts/port.sh "$NAME" "${ISO:-$GAME/disc.iso}" --native-only --widescreen '
            '--pnach "$HERE/gow-native-fullscreen.pnach" --pnach-section "Native fullscreen")')
if "gow-native-fullscreen.pnach" not in t:
    assert t.count(port_old) == 1, "convert.sh port line anchor moved"
    t = t.replace(port_old, port_new)
    print("convert.sh: port.sh gets --widescreen + Hor+ native pnach")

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
if "GOW_ASPECT_MODES" not in t:
    inject += r'''# GOW_ASPECT_MODES: Settings aspect selector Native / 16:9 / 4:3 / Stretch.
# Native = Hor+ FOV at the iPhone 14 landscape aspect (852x393), present
# fitted to that aspect: fills the screen, no stretch. 16:9 / 4:3 fit
# with minimal bars for the aspect difference only. Stretch fills by
# stretching a 16:9 picture. The shell writes the mode to
# Documents/gow-aspect.txt before the engine starts.
python3 - "$REPO" <<'PYEOF'
import pathlib, re, sys
repo = pathlib.Path(sys.argv[1])
HELPER = r"""
// GOW_ASPECT_MODES: 0 native (852x393 Hor+), 1 16:9, 2 4:3, 3 stretch.
static int gow_aspect_mode() {
    static int mode = -1;
    if (mode < 0) {
        mode = 0;
        if (const char *home = std::getenv("HOME")) {
            char path[1024];
            std::snprintf(path, sizeof path, "%s/Documents/gow-aspect.txt", home);
            if (std::FILE *f = std::fopen(path, "r")) {
                char buf[64] = {};
                if (std::fgets(buf, sizeof buf, f)) {
                    if (std::strstr(buf, "16:9")) mode = 1;
                    else if (std::strstr(buf, "4:3")) mode = 2;
                    else if (std::strstr(buf, "stretch")) mode = 3;
                }
                std::fclose(f);
            }
        }
    }
    return mode;
}
"""
# --- PCSX2 present (wire.cpp) ---
wire = repo / "runtime/src/gs/pcsx2/wire.cpp"
t = wire.read_text()
if "GOW_ASPECT_MODES" not in t:
    assert t.count("#include <cstring>\n") == 1, "wire.cpp include anchor moved"
    t = t.replace("#include <cstring>\n", "#include <cstring>\n#include <cstdio>\n", 1)
    anchor = "FixSettings g_fixes;\n"
    assert t.count(anchor) == 1, "wire.cpp g_fixes anchor moved"
    helper = HELPER + r"""
static void gow_apply_aspect(bool plain) {
    AspectRatioType type;
    float custom = 0.0f;
    switch (gow_aspect_mode()) {
    case 1: type = AspectRatioType::R16_9; break;
    case 2: type = AspectRatioType::R4_3; break;
    case 3: type = AspectRatioType::Stretch; break;
    default: type = AspectRatioType::RAuto4_3_3_2; custom = 852.0f / 393.0f; break;
    }
    EmuConfig.GS.AspectRatio = type;
    EmuConfig.CurrentAspectRatio = type;
    EmuConfig.CurrentCustomAspectRatio = custom;
    EmuConfig.GS.IntegerScaling = false;
    EmuConfig.GS.PCRTCOverscan = false;
    EmuConfig.GS.StretchY = 100.0f;
    if (plain) {
        g_plain.AspectRatio = type;
        GSConfig.AspectRatio = type;
    }
}
"""
    t = t.replace(anchor, anchor + helper, 1)
    old_open = ("\tEmuConfig.GS.AspectRatio = options.widescreen ? AspectRatioType::R16_9 : AspectRatioType::R4_3;\n"
                "\tEmuConfig.CurrentAspectRatio = EmuConfig.GS.AspectRatio; // the one the present reads\n")
    assert t.count(old_open) == 1, "wire.cpp open aspect anchor moved"
    t = t.replace(old_open, "\tgow_apply_aspect(false); // GOW_ASPECT_MODES: selector wins over --widescreen\n", 1)
    old_set = ("void set_widescreen(bool wide)\n{\n"
               "\tconst AspectRatioType now = wide ? AspectRatioType::R16_9 : AspectRatioType::R4_3;\n"
               "\tif (EmuConfig.CurrentAspectRatio == now)\n"
               "\t\treturn;\n"
               "\tg_plain.AspectRatio = EmuConfig.GS.AspectRatio = GSConfig.AspectRatio = now;\n"
               "\tEmuConfig.CurrentAspectRatio = now; // the one the present reads\n"
               "}\n")
    assert t.count(old_set) == 1, "wire.cpp set_widescreen anchor moved"
    t = t.replace(old_set,
                  "void set_widescreen(bool wide)\n{\n\t(void)wide; // GOW_ASPECT_MODES: the Settings selector wins\n\tgow_apply_aspect(true);\n}\n", 1)
    wire.write_text(t)
print("wire.cpp: PCSX2 present follows aspect selector (native custom aspect, no stretch)")
# --- classic GPU present (gpu.cpp) ---
gpu = repo / "runtime/src/gs/gpu/gpu.cpp"
t = gpu.read_text()
if "GOW_ASPECT_MODES" not in t:
    anchor = 'const char *const kEntryPoints[kPipelines] = {"upload", "copy_read", "copy_write", "load_clut", "display", "raster", "resolve", "snapshot", "decode", "zmerge"};\n'
    assert t.count(anchor) == 1, "gpu.cpp entry points anchor moved"
    helper = HELPER + r"""
static float gow_present_aspect(float surface) {
    switch (gow_aspect_mode()) {
    case 1: return 16.0f / 9.0f;
    case 2: return 4.0f / 3.0f;
    case 3: return surface > 0.0f ? surface : 16.0f / 9.0f; // stretch: fill
    default: return 852.0f / 393.0f; // native Hor+, fitted, no stretch
    }
}
"""
    t = t.replace(anchor, anchor + helper, 1)
    pat = re.compile(r"(const float (\w+) = static_cast<float>\(g_surface_width\), (\w+) = static_cast<float>\(g_surface_height\);\n\s*)"
                     r"const float aspect = g_options\.widescreen \? 16\.0f / 9\.0f : 4\.0f / 3\.0f;")
    t, n = pat.subn(lambda m: m.group(1) + f"const float aspect = gow_present_aspect({m.group(3)} > 0.0f ? {m.group(2)} / {m.group(3)} : 16.0f / 9.0f); // GOW_ASPECT_MODES", t)
    assert n == 4, f"gpu.cpp aspect anchors moved (found {n})"
    gpu.write_text(t)
    print(f"gpu.cpp: {n} classic presents follow aspect selector")
else:
    print("gpu.cpp: aspect modes already in place")
# --- game FOV words (system.cpp) ---
system = repo / "runtime/src/system.cpp"
t = system.read_text()
if "GOW_ASPECT_MODES" not in t:
    anchor = "void apply_patches(bool boot) {\n"
    assert t.count(anchor) == 1, "system.cpp apply_patches anchor moved"
    t = t.replace(anchor, HELPER + anchor, 1)
    old_end = """    if (g_wide_original.size() == g_options.wide_patches.size())
        for (std::size_t i = 0; i < g_options.wide_patches.size(); ++i) {
            const Patch &p = g_options.wide_patches[i];
            write_patch_word(p.address, p.bytes, g_options.widescreen ? p.value : g_wide_original[i]);
        }
}
"""
    assert t.count(old_end) == 1, "system.cpp apply_patches end anchor moved"
    override = """    if (g_wide_original.size() == g_options.wide_patches.size())
        for (std::size_t i = 0; i < g_options.wide_patches.size(); ++i) {
            const Patch &p = g_options.wide_patches[i];
            write_patch_word(p.address, p.bytes, g_options.widescreen ? p.value : g_wide_original[i]);
        }
    // GOW_ASPECT_MODES: the Hor+ projection expands by 0.75 x aspect;
    // write the selected aspect into the game's three aspect floats
    // and its widescreen flag, after patches.txt, every frame.
    if (!g_other_program) {
        const int mode = gow_aspect_mode();
        const float aspect = (mode == 1 || mode == 3) ? 16.0f / 9.0f
                             : (mode == 2 ? 4.0f / 3.0f : 852.0f / 393.0f);
        std::uint32_t bits;
        std::memcpy(&bits, &aspect, sizeof bits);
        write_patch_word(0x002FD930, 4, bits);
        write_patch_word(0x002FD968, 4, bits);
        write_patch_word(0x0032F1B0, 4, bits);
        write_patch_word(0x0029CC90, 1, mode == 2 ? 0 : 1);
    }
}
"""
    t = t.replace(old_end, override, 1)
    system.write_text(t)
print("system.cpp: game aspect floats follow selector (Hor+ FOV per mode)")
PYEOF
'''
if "GOW_PREFLIGHT" not in t:
    # Fail fast on shell compile errors (runs #7/#8 burned ~14 min in
    # Convert before dying on GowShell.mm), and surface the real error
    # as GitHub annotations: raw Actions logs are admin-only, but
    # ::error:: lines show in the run annotations anyone can read.
    inject += r'''# GOW_PREFLIGHT
fail() {
    printf '\n!! %s\n' "$*"
    printf '::error::%s\n' "$*"
    sleep 2 # let the tee'd log flush
    { grep -h -m 6 'error:' "$OUT/gowshell-preflight.log" 2>/dev/null; tail -n 40 "$LOG" 2>/dev/null; } | cut -c1-400 | sed 's/%/%25/g' | while IFS= read -r line; do
        printf '::error::%s\n' "$line"
    done
    printf '@@ log %s\n' "$LOG"
    exit 1
}
echo "Preflight: syntax-checking GowShell.mm for iOS (MRC, like the real build)..."
"$CXX_IOS" -fsyntax-only -x objective-c++ -std=gnu++20 -fno-objc-arc -fblocks \
    -target "arm64-apple-ios$IOS_MIN" -isysroot "$SDK" \
    "$REPO/host/gowshell.mm" > "$OUT/gowshell-preflight.log" 2>&1 || {
        cat "$OUT/gowshell-preflight.log"
        fail "GowShell.mm does not compile for iOS (preflight, see lines above)"
    }
echo "Preflight: GowShell.mm OK"
'''
if inject:
    t = t.replace(anchor, anchor + inject)
    print("convert.sh: GowShell + aspect-mode injection added")
else:
    print("convert.sh: already injected")
convert.write_text(t)
