# God of War (PS2) → iOS — private build repo

**Credits: DuoKit Converter provided by [b8td](https://github.com/b8td) — thank you!**
Recompiler: exoteric33/ps2-native-recomp. Renderer: PCSX2 Metal GS.

Private repo. No game files in Git, ever: the disc, the DuoKit assets zip
(framework + stage art) and the finished IPA live only in private Google
Drive. CI downloads them, builds on a Mac runner, uploads the IPA back to
Drive. No Actions artifacts, no Releases.

## Status
- Linux preview verified 2026-12-21: SCUS_973.99 boots, title / difficulty /
  opening cliff cutscene render clean, 103 EE units, 423 VU programs,
  explore round 1 hit 3600-frame limit with 0 new entry points.
- iOS/device: NOT yet verified. First CI build + iPhone 14 test decides.

## iPhone 14 defaults (stage/game.plist in assets zip)
- Version **1.0** (Build = CI run number), bundle `com.squirtledev.godofwar`
- Resolution default **2×** (DuoKit default 3× is heavy for A15), frame
  generation **off**, native fullscreen, PS2 touch overlay + controller
  via DuoKit launcher, shaders compiled at build time (Metal23.metallib).
- Performance profiles (Settings → Performance, 2026-12-30): **Cool 1×**,
  **Balanced 2×** (default; one 1× launch after a hot session, then back),
  **Quality 2×** (512MB texture budget, 8× anisotropy). Inner resolution is
  fixed at game start, so thermal/memory-pressure step-downs live are the
  texture-pool budget + anisotropy hook values. Engine: FIFO present (no
  mailbox thrown-away frames), vsync queue 1, duplicate-frame skip, shader
  cache on, no-spin frame pacing, audio steer 75ms with the iOS IO buffer
  matched to the 1024-frame SDL block. Shell watchdog throttled (it was
  walking the view tree + redrawing controls 4×/sec), background pauses
  the display link and clears inputs, `GOW.log` gets fps/thermal/free-RAM
  stats every 30s.
- Build 15 (2026-12-31, rain-scene stability, graphics preserved):
  stale `PS2_SCALE`/`scale` file values are synced to the effective
  profile scale before launch (an explicit stored high resolution is
  honored and logged, never silently cut); Fair/slightly-warm thermal
  state no longer cuts texture pool/anisotropy or marks the session
  hot, so rain dips cannot downgrade the next launch to 1×; GS draw
  buffering + GPU palette conversion cut per-draw overhead for
  rain/particles at the same resolution/blending/filtering; audio
  steer headroom restored 75→90ms; interpreted VU1 calls log from the
  first hit with totals; first memcard page write logs once so a
  save+reload device test proves writes. CI-verified only until the
  iPhone 16 Pro Max rain test reports back.
- Build 16 (2026-12-31, device feedback iPhone 16 Pro Max): rain
  improved on build 15, drops remain. Free-floating left stick
  (origin where thumb lands, knob follows, release recenters);
  God of War themed controls (dark stone, bronze borders, blood-red
  held state, serif labels, Greek-key stick ticks); ROLL button
  pulses full right-stick deflection in the left-stick direction
  (forward if neutral) and finger-look swipes past 28pt snap to
  full deflection, fixing failed evade flicks; SAVE/LOAD pills call
  the engine's real quick save/load (save anytime, toast confirms);
  backgrounding deactivates the audio session (music no longer
  keeps playing), clears inputs, flushes the memory card.
  MetalFX upscale setting (default on except Quality): shell checks
  the MTLFXSpatialScaler class on device; engine renders 1.5x
  internal instead of 2x and upscales in the GS present with CAS
  SharpenAndResize + FXAA. Honest limit: DuoKit's present does not
  expose its drawable for a direct MTLFX encode, so CAS does the
  sharpening; scaler absent or setting off = full internal scale.
- Build 17 (2027-01-01, overnight optimization, graphics untouched):
  shell main-thread cost cut — touch overlay controls are cached
  (was 17 dictionaries + 17 defaults reads per draw/hit-test/touch
  move), redraws are per-control dirty rects instead of the whole
  full-screen transparent overlay on every touch move, held-state
  is a precomputed set, watchdog no longer re-fronts the overlay
  layer twice a second, GOW.log appends through a cached handle
  (roll pulses no longer open/seek/close the file mid-game), and
  the 30s stats line now logs worst 1s fps for rain profiling.
  Engine (GOW_PERF3): PCSX2 OSD indicators, video/audio capture
  enablement and texture dump/replacement machinery default ON in
  GS config; the shell exposes none of it, so it is all switched
  off — same resolution/blending/filtering/dithering/mipmaps and
  the autoFlush/halfPixelOffset game fixes stay exactly as build
  16. CI-verified only, NOT device-verified: test rain fps/worst,
  controls press/stick redraw, SAVE/LOAD toast, background silence.
- Build 18 (2027-01-01, overnight audit fixes, graphics untouched):
  SAVE/LOAD toast geometry is bounds-based (dirty-rect sizing clipped
  it); backgrounding/foregrounding clears overlay touches/roll/stick
  so inputs cannot stick; ROLL pulse expiry is checked every frame
  (0.16s as designed, was 0.33-0.49s via a 20-tick check); Add Disc
  is one background copy into Documents/Inbox staging with size +
  free-space verification and an atomic swap (was: picker copy + two
  main-thread copies, good disc deleted first, errors ignored);
  Finger Look Off actually disables look swipes (was fake); touch
  buttons publish as a diff only on change, so a real controller is
  no longer stomped 60x/s (stick release likewise checks ownership);
  Touch Layout editor gains SAVE/LOAD/ROLL and layout moves now
  invalidate the controls cache; Native aspect carries the real
  screen aspect for Hor+ fill on any iPhone (no bars, no stretch).
  Build number is stamped explicitly in CI (run number != build).
  NOT device-verified; IPA pending a Mac build (convert.sh needs
  Xcode's Metal compiler; no Linux/xtool route for this recomp).
- convert.sh patched: `CPU=apple-a15` (was apple-a17), upstream pinned
  `265be956`. IOS_MIN stays 26.0 (DuoKit frame processors; device iOS 27).

## Launcher UI
Approved mock spec is in `LAUNCHER-SPEC.md`. Honest limit: DuoKit's
launcher is a closed prebuilt framework — it cannot be restyled to the
mock. Build 1 ships the stock DuoKit launcher (proven touch/settings/
saves) with our icon/cover/defaults. The approved custom UI needs our own
launcher shell implementing the NFSDUO04 hook table (documented in
`tools/apply_duokit.py` inside the assets zip) — phase 2, after the game
is device-verified. FPS counter / RAM line likewise phase 2 unless the
stock launcher already shows them (check on device).

## Secrets (Settings → Secrets and variables → Actions)
`GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GOOGLE_REFRESH_TOKEN`
(same values as the Ottsel build repo), `DRIVE_ISO_FILE_ID`,
`DRIVE_ASSETS_FILE_ID`.

## Run
Actions → **Build God of War iOS IPA** → Run workflow. First build
30–60+ min (runtime + renderer compile once per runner, so every CI run
is a "first" build). IPA lands in Drive as `GodOfWar-1.0-build<N>.ipa`.
Sign/install with your own method, then copy the ISO into the app
(Files → On My iPhone → God of War), open, CONTINUE/Play.
