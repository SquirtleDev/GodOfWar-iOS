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
# GowShell uses CTFontManagerRegisterGraphicsFont + UTTypeItem +
# AVAudioSession; none is in DuoKit's link list, so the iOS link
# would fail without them.
if "UniformTypeIdentifiers" not in t:
    old = '"-framework CoreHaptics"'
    assert t.count(old) == 1, "ios-app.cmake framework anchor moved"
    p.write_text(t.replace(old, '"-framework CoreText" "-framework UniformTypeIdentifiers" "-framework AVFoundation" ' + old))
print("ios-app.cmake: CoreText + UniformTypeIdentifiers + AVFoundation linked")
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
// GOW_ASPECT_MODES: 0 native (Hor+ at the real screen aspect the
// shell writes after the mode), 1 16:9, 2 4:3, 3 stretch.
static float gow_native_aspect_cache = 852.0f / 393.0f;
static int gow_aspect_mode() {
    static int mode = -1;
    if (mode < 0) {
        mode = 0;
        if (const char *home = std::getenv("HO" "ME")) {
            char path[1024];
            std::snprintf(path, sizeof path, "%s/Documents/gow-aspect.txt", home);
            if (std::FILE *f = std::fopen(path, "r")) {
                char buf[64] = {};
                if (std::fgets(buf, sizeof buf, f)) {
                    if (std::strstr(buf, "16:9")) mode = 1;
                    else if (std::strstr(buf, "4:3")) mode = 2;
                    else if (std::strstr(buf, "stretch")) mode = 3;
                    float screen_aspect = 0.0f;
                    if (std::sscanf(buf, "%*s %f", &screen_aspect) == 1 &&
                        screen_aspect > 1.3f && screen_aspect < 2.6f)
                        gow_native_aspect_cache = screen_aspect;
                }
                std::fclose(f);
            }
        }
    }
    return mode;
}
static float gow_native_aspect() {
    (void)gow_aspect_mode();
    return gow_native_aspect_cache;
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
    default: type = AspectRatioType::RAuto4_3_3_2; custom = gow_native_aspect(); break;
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
    default: return surface > 0.0f ? surface : gow_native_aspect(); // native Hor+ fill: exact screen aspect, no bars, no stretch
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
                             : (mode == 2 ? 4.0f / 3.0f : gow_native_aspect());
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

if "GOW_PERF" not in t:
    inject += r"""# GOW_PERF: heat/frame-drop engine tuning (2026-12-30).
# wire.cpp (PCSX2 GS): FIFO present instead of mailbox (mailbox
# renders frames that get thrown away = heat), vsync queue 1,
# duplicate-frame skip on, shader cache on (metallib is compiled
# at build time; the cache keeps pipeline state across launches),
# OSD indicators off, texture preloading Partial on Cool / Full
# otherwise, trilinear off on Cool. Profile comes from
# Documents/gow-perf.txt, which the shell writes at launch.
# window.cpp (host pacing/audio): wait_until no longer spin-yields
# the last 2ms of every frame (a full core at 60Hz = heat); it
# sleeps to 0.25ms before the edge. Audio steer target 90->75ms
# (shell matches the iOS IO buffer to the 1024-frame SDL block).
python3 - "$REPO" <<'PYEOF'
import pathlib, sys
repo = pathlib.Path(sys.argv[1])
wire = repo / "runtime/src/gs/pcsx2/wire.cpp"
t = wire.read_text()
if "GOW_PERF" not in t:
    anchor = "FixSettings g_fixes;\n"
    assert t.count(anchor) == 1, "wire.cpp g_fixes anchor moved (perf)"
    helper = r'''
// GOW_PERF: 0 cool, 1 balanced, 2 quality (Documents/gow-perf.txt).
static int gow_perf_profile() {
    static int profile = -1;
    if (profile < 0) {
        profile = 1;
        if (const char *home = std::getenv("HOME")) {
            char path[1024];
            std::snprintf(path, sizeof path, "%s/Documents/gow-perf.txt", home);
            if (std::FILE *f = std::fopen(path, "r")) {
                char buf[64] = {};
                if (std::fgets(buf, sizeof buf, f)) {
                    if (std::strstr(buf, "cool")) profile = 0;
                    else if (std::strstr(buf, "quality")) profile = 2;
                }
                std::fclose(f);
            }
        }
    }
    return profile;
}
static void gow_apply_perf(Pcsx2Config::GSOptions &gs) {
    const int profile = gow_perf_profile();
    gs.DisableMailboxPresentation = true; // FIFO: no thrown-away frames
    gs.VsyncQueueSize = 1;
    gs.SkipDuplicateFrames = true;
    gs.DisableShaderCache = false;
    gs.OsdShowIndicators = false;
    gs.TexturePreloading = profile == 0 ? TexturePreloadingLevel::Partial
                                        : TexturePreloadingLevel::Full;
    if (profile == 0) {
        gs.TriFilter = TriFiltering::Off;
        gs.Dithering = 0;
    }
}
'''
    t = t.replace(anchor, anchor + helper, 1)
    old = "\tEmuConfig.GS.FXAA = false;\n"
    assert t.count(old) == 1, "wire.cpp FXAA anchor moved (perf)"
    t = t.replace(old, old + "\tgow_apply_perf(EmuConfig.GS); // GOW_PERF\n", 1)
    old_scale = "\tnext.TexturePreloading = std::min(next.TexturePreloading, GSConfig.TexturePreloading);\n"
    assert t.count(old_scale) == 1, "wire.cpp set_scale anchor moved (perf)"
    t = t.replace(old_scale, old_scale + "\tgow_apply_perf(next); // GOW_PERF: keep tuning across scale changes\n", 1)
    wire.write_text(t)
print("wire.cpp: FIFO present, vsync queue 1, shader cache on, profile texture/trilinear")
window = repo / "host/window.cpp"
t = window.read_text()
if "GOW_PERF" not in t:
    old_wait = '''        if (left_ms > 2.0) SDL_Delay(static_cast<Uint32>(left_ms - 1.5));
        else std::this_thread::yield();'''
    assert t.count(old_wait) == 1, "window.cpp wait_until anchor moved (perf)"
    t = t.replace(old_wait, '''        // GOW_PERF: sleep instead of spin-yielding the last 2ms of
        // every frame (that was a full core burning at 60Hz).
        if (left_ms > 0.35)
            std::this_thread::sleep_for(std::chrono::duration<double, std::milli>(left_ms - 0.25));
        else
            std::this_thread::yield();''', 1)
    old_steer = "constexpr double kSteerMs = 90.0;"
    assert t.count(old_steer) == 1, "window.cpp kSteerMs anchor moved (perf)"
    t = t.replace(old_steer, "constexpr double kSteerMs = 75.0; // GOW_PERF: shell matches iOS IO buffer to the SDL block", 1)
    window.write_text(t)
print("window.cpp: no-spin frame pacing, audio steer 75ms")
PYEOF
"""
if "GOW_PERF2" not in t:
    # GOW_PERF2 (2026-12-31, build 15): rain-scene stability on
    # A18 Pro without touching graphics at the chosen profile.
    # wire.cpp: draw buffering merges the many small transparent
    # draws rain/particles produce into fewer, larger GPU draws
    # (same pixels, less CPU/driver overhead per frame); GPU
    # palette conversion keeps CLUT work off the CPU; framebuffer
    # fetch stays enabled (Metal supports it on the test device);
    # no synchronous MTGS, no spin-waiting on readbacks.
    # ManualUserHacks keeps the game's own halfPixelOffset/autoFlush
    # fixes from being masked back off. Resolution, blending
    # accuracy, texture filtering, anisotropy and dithering are
    # NOT changed here: profile graphics stay exactly as chosen.
    # window.cpp: audio steer target back 75->90ms; build 14 cut
    # the headroom and the queue ran dry when the game dipped
    # below realtime in the rain scene.
    # vu_micro.cpp: interpreted VU1 calls log from the first hit
    # (then every 500) with totals, instead of hiding under a
    # 5000-call threshold, so fallback cost is visible in logs.
    # sio2.cpp: first memcard page write logs once, so a device
    # save test proves writes happen (boot mc2man probing alone
    # proves nothing either way).
    inject += r"""# GOW_PERF2: rain/particle efficiency, audio headroom, VU + memcard visibility
python3 - "$REPO" <<'PYEOF'
import pathlib, sys
repo = pathlib.Path(sys.argv[1])
wire = repo / "runtime/src/gs/pcsx2/wire.cpp"
t = wire.read_text()
if "GOW_PERF2" not in t:
    old = '''    if (profile == 0) {
        gs.TriFilter = TriFiltering::Off;
        gs.Dithering = 0;
    }
}'''
    assert t.count(old) == 1, "wire.cpp gow_apply_perf tail anchor moved (perf2)"
    t = t.replace(old, '''    if (profile == 0) {
        gs.TriFilter = TriFiltering::Off;
        gs.Dithering = 0;
    }
    // GOW_PERF2: same pixels, less per-draw overhead. Draw
    // buffering is the rain/particle win; GPU palette conversion
    // keeps CLUT conversion off the CPU. ManualUserHacks stops
    // MaskUserHacks from wiping these (and the game's own
    // halfPixelOffset/autoFlush fixes) back off.
    gs.ManualUserHacks = true;
    gs.UserHacks_DrawBuffering = true;
    gs.GPUPaletteConversion = true;
    gs.DisableFramebufferFetch = false;
    gs.SynchronousMTGS = false;
    gs.HWSpinGPUForReadbacks = false;
    gs.HWSpinCPUForReadbacks = false;
}''', 1)
    wire.write_text(t)
print("wire.cpp: GOW_PERF2 draw buffering + GPU palette, graphics untouched")
window = repo / "host/window.cpp"
t = window.read_text()
if "GOW_PERF2" not in t:
    old = "constexpr double kSteerMs = 75.0; // GOW_PERF: shell matches iOS IO buffer to the SDL block"
    assert t.count(old) == 1, "window.cpp kSteerMs anchor moved (perf2)"
    t = t.replace(old, "constexpr double kSteerMs = 90.0; // GOW_PERF2: restore headroom; 75ms ran dry under slowdown", 1)
    window.write_text(t)
print("window.cpp: GOW_PERF2 audio steer back to 90ms")
vu = repo / "runtime/src/vu_micro.cpp"
t = vu.read_text()
if "GOW_PERF2" not in t:
    old = '''        ++misses[pc];
        if (++interpreted % 5000 == 0) {'''
    assert t.count(old) == 1, "vu_micro.cpp interpreted log anchor moved (perf2)"
    t = t.replace(old, '''        ++misses[pc];
        // GOW_PERF2: log from the first interpreted call, then
        // every 500, with compiled/interpreted totals.
        if (++interpreted == 1 || interpreted % 500 == 0) {''', 1)
    vu.write_text(t)
print("vu_micro.cpp: GOW_PERF2 interpreted calls log from first hit")
sio2 = repo / "runtime/src/iop/sio2.cpp"
t = sio2.read_text()
if "GOW_PERF2" not in t:
    old = "        if (cmd == 0x22) ++c.writes;"
    assert t.count(old) == 1, "sio2.cpp memcard write anchor moved (perf2)"
    t = t.replace(old, '''        if (cmd == 0x22 && ++c.writes == 1)
            std::fprintf(stderr, "[mc] first page write this run (GOW_PERF2): saves reach the card\\n");''', 1)
    sio2.write_text(t)
print("sio2.cpp: GOW_PERF2 first memcard write logs once")
PYEOF
"""
if "GOW_METALFX" not in t:
    inject += r'''# GOW_METALFX: 1.5x internal + CAS/FXAA upscale when setting on
python3 - "$REPO" <<'PYEOF'
import pathlib, sys
repo = pathlib.Path(sys.argv[1])
wire = repo / "runtime/src/gs/pcsx2/wire.cpp"
t = wire.read_text()
if "GOW_METALFX" not in t:
    if "#include <cstdio>" not in t:
        t = t.replace("#include <cstdlib>", "#include <cstdio>\n#include <cstdlib>", 1)
    old = "    gs.ManualUserHacks = true;"
    assert t.count(old) == 1, "wire.cpp perf2 anchor moved (metalfx)"
    block = """    // GOW_METALFX: lower internal scale, upscale in present.
    {
        bool metalfx = false;
        if (const char *home = std::getenv("HOME")) {
            char path[1024];
            std::snprintf(path, sizeof path, "%s/Documents/gow-metalfx.txt", home);
            if (std::FILE *f = std::fopen(path, "r")) {
                char buf[16] = {};
                if (std::fgets(buf, sizeof buf, f))
                    metalfx = std::strstr(buf, "on") != nullptr;
                std::fclose(f);
            }
        }
        if (metalfx && profile != 2) {
            if (gs.UpscaleMultiplier > 1.5f) gs.UpscaleMultiplier = 1.5f;
            gs.CASMode = GSCASMode::SharpenAndResize;
            gs.FXAA = true;
            std::fprintf(stderr, "[gs] GOW_METALFX on: internal %.2fx + CAS upscale\\n",
                         static_cast<double>(gs.UpscaleMultiplier));
        }
    }
"""
    t = t.replace(old, block + old, 1)
    wire.write_text(t)
print("wire.cpp: GOW_METALFX 1.5x internal + CAS/FXAA upscale")
PYEOF
'''
if "GOW_PERF3" not in t:
    # GOW_PERF3 (build 17): same-pixel GS overhead removal.
    # PCSX2 defaults ship OSD capture/input-rec indicators,
    # video+audio capture enablement and texture-dump flags ON;
    # the shell exposes none of those features, so their per-frame
    # checks are pure overhead in busy scenes (rain). Resolution,
    # blending, filtering, dithering, mipmaps, autoFlush and
    # halfPixelOffset game fixes: untouched.
    inject += r"""# GOW_PERF3: OSD/capture/dump machinery off, graphics untouched
python3 - "$REPO" <<'PYEOF'
import pathlib, sys
repo = pathlib.Path(sys.argv[1])
wire = repo / "runtime/src/gs/pcsx2/wire.cpp"
t = wire.read_text()
if "GOW_PERF3" not in t:
    old = "    gs.HWSpinCPUForReadbacks = false;\n}"
    assert t.count(old) == 1, "wire.cpp gow_apply_perf end anchor moved (perf3)"
    t = t.replace(old, '''    gs.HWSpinCPUForReadbacks = false;
    // GOW_PERF3: no OSD, no capture, no texture dump/replacement
    // machinery (shell exposes none of it); same pixels.
    gs.OsdShowSpeed = gs.OsdShowFPS = gs.OsdShowVPS = false;
    gs.OsdShowResolution = gs.OsdShowGSStats = gs.OsdShowCPU = false;
    gs.OsdShowGPU = gs.OsdShowGPUDebug = gs.OsdShowGPUStats = false;
    gs.OsdShowFrameTimes = gs.OsdShowHardwareInfo = false;
    gs.OsdShowVersion = gs.OsdShowSettings = gs.OsdshowPatches = false;
    gs.OsdShowInputs = gs.OsdShowVideoCapture = gs.OsdShowInputRec = false;
    gs.OsdShowTextureReplacements = false;
    gs.EnableVideoCapture = gs.EnableAudioCapture = false;
    gs.DumpReplaceableTextures = gs.DumpReplaceableMipmaps = false;
    gs.DumpDirectTextures = gs.DumpPaletteTextures = false;
    gs.LoadTextureReplacements = gs.PrecacheTextureReplacements = false;
    gs.DumpGSData = gs.SaveRT = gs.SaveFrame = gs.SaveTexture = false;
    gs.HWAA1 = false;
    gs.ShadeBoost = false;
    gs.TVShader = 0;
}''', 1)
    wire.write_text(t)
print("wire.cpp: GOW_PERF3 OSD/capture/dump off")
PYEOF
"""
if "GOW_FAILLOG" not in t:
    inject += r"""# GOW_FAILLOG: surface renderer failure reason as annotations
gow_faillog() { for f in "$REPO"/build/renderer-native-*/failed.log; do if [ -f "$f" ]; then echo "::error::FAILEDLOG $f"; tail -30 "$f" | while IFS= read -r l; do echo "::error::$l"; done; fi; done; }
trap gow_faillog EXIT
"""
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
