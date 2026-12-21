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
