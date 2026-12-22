# Approved launcher UI spec (user-locked 2026-12-21)

Mock: temple/Kratos backdrop (user-supplied image = stage Cover.jpg),
compact landscape panels, icon 3 back-shot with actual God of War logo
at bottom of icon (approved, in stage icons).

- Title GOD OF WAR; bold text font 14 = Noto Serif SemiBold; regular text
  clean sans. Switches clean red/grey, NO lines/dashes/highlights.
- RAM line under "PS2 • USA • Native recomp", left-aligned same margin,
  green dot vertically centered with text: `● 3.8/6.0 GB Free`
  (live value on device; format exactly `X.X/6.0 GB Free`, no "RAM",
  no "available", no bar, not bold).
- Main button: CONTINUE (save present). Add Disc / Saves / Touch Layout.
- Settings: resolution, frame cap, FPS counter toggle, touch overlay
  toggle, texture budget, shader pre-warm, frame generation off,
  native fullscreen.
- Bottom row: just `1.0` bottom-left (no "Version", no "Build"),
  `Controller supported` text (no controller icon).
- NO b8td credit in launcher UI — credit lives in README only.
- Touch overlay: PS2 buttons, controller support required.
- FPS counter in game (setting), performance settings for iPhone 14.

Implementation note: stock DuoKit launcher (closed framework) cannot
match this. Phase 2 = own shell over NFSDUO04 hook table: startMenu,
buttons/sticks, poolBudget, presents (FPS), anisotropy, placePicture.

Phase 2 implemented 2026-12-21: shell/GowShell.mm + scripts/apply_shell.py.
Custom shell in front of DuoKit, real DK5.* settings, CONTINUE auto-taps
Play in stock menu (fallback if not found), FPS/RAM HUD from presents
counter, Add Disc copies to Documents/Inbox, no credit in launcher.
Device-verified smooth on stock build before Phase 2; Phase 2 itself
needs CI + device retest.

Fix 2026-12-21 (device screenshot): panels overlapped/clipped because
absolute sizes exceeded a landscape phone panel. Shell now uses mock
proportions inside the safe area, bounded shrink-to-fit labels, clipped
panels, compact rows; CONTINUE/Save 1 always; drawn play triangle and
green dot (no emojis/symbol glyphs anywhere in the launcher); bottom
1.0 / Controller supported clear of the buttons; FPS counter defaults
On before rows build. Native fullscreen fill, no black bars: stage
Widescreen=true (--widescreen), PCSX2 present AspectRatioType::Stretch,
classic GPU blit full surface, keys.ini widescreen pinned on, Fullscreen
switch locked On/Native. All applied by scripts/apply_shell.py at CI
time; no workflow re-upload needed, just rerun the workflow.

Exact-mock pass 2026-12-21 (user: preview did not look the same):
compared fixed preview vs user mock (1170x541) side by side. Diffs were
panels too tall/narrow/opaque with huge radius (safe-area layout),
settings values right-aligned, switches oversized/clipped, detail text
right-aligned, preview rendered in a wider stand-in font. Shell now uses
exact mock fractions of the full frame (left x38 y38 w465 h465, right
x545 w588 of 1170x541), panel black 0.74 alpha radius 14 hairline border,
inner margin 22, icon 65, serif 26/25/24/17 (title/CONTINUE/SETTINGS/
secondary), sans 13/14/12, buttons 45/38 high radius 10 gap 9, secondary
details left-aligned column at +151, settings values left-aligned column
at panel+231, switches scaled 0.94x0.76 (mock 48x23pt), dividers 0.25.
Preview re-rendered at mock size with the real embedded Noto Serif
SemiBold: your_files/gow-launcher-mock-vs-new.png. Backdrop crop differs
slightly (stage Cover.jpg aspect-fill vs mock crop). Not device-verified
until next CI run + install.
