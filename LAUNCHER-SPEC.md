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

## Portrait, Touch Layout editor, aspect modes (2026-12-21 night)

- Orientation: landscape is the exact approved mock (panel fractions
  unchanged). Portrait stacks the same two panels full-width
  (16pt margins, 352pt each, 14pt gap) with the settings value column
  moved left so nothing truncates; a scroll view only scrolls on
  screens too short for both panels. Rotation relayouts live.
- Touch Layout opens an in-shell editor only: it never hands over to
  DuoKit and never starts the game. PS2 controls (L2/L1/R1/R2, D-pad,
  both sticks, triangle/square/circle/cross drawn as shapes,
  SELECT/START) are draggable, positions persist in
  `GOW.touchLayout.*`, Reset restores defaults, Done returns.
  Show/hide toggle: `GOW.touchHidden` + `DK5.touchMode` 1/0 (enum
  undocumented in the closed framework, not device-proven); editor
  preview dims while hidden but stays editable.
- Aspect ratio selector (Settings, replaces the Fullscreen switch):
  Native / 16:9 / 4:3 / Stretch, tap to cycle, stored in
  `GOW.aspectMode`, written to `Documents/gow-aspect.txt` for the
  engine. Applies next launch.
  - Native (default): Hor+ FOV patch
    (`patches/SCUS-97399_D6385328.pnach`, PCSX2 Widescreen 16:9 by
    nemesis2000 & CRASHARKI adapted: aspect floats 1.778 -> 2.168,
    menu factor 1/1.778 -> 1/2.168) fills the 852x393 screen by
    showing more on the sides. No stretch, no bars in landscape.
  - 16:9: Hor+ at 16:9, minimal side bars for the aspect difference.
  - 4:3: original FOV/picture, side bars.
  - Stretch: 16:9 picture stretched to fill.
  - Engine: `scripts/apply_shell.py` adds the pnach to port.sh and
    injects mode readers into system.cpp (game aspect floats +
    widescreen flag per mode), wire.cpp (PCSX2 present, native =
    custom aspect ratio) and gpu.cpp (classic present). The old
    stretch-to-fill present patch is removed.
  - Not device-verified yet: HUD/menu/FMV framing and culling at
    2.168 aspect, menu-background factor in non-native modes,
    DK5.touchMode enum.

## Landscape gameplay, circled D-pad, L3/R3, finger look (2026-12-21 night)

- Orientation: launcher/start menu portrait + landscape; gameplay
  landscape only. At CONTINUE the shell pins every non-shell view
  controller class (SDL/DuoKit, incl. menus presented later) to
  `UIInterfaceOrientationMaskLandscape` and requests a landscape
  scene geometry update; from portrait it waits for the rotation
  before handing over so DuoKit never sizes for portrait.
- D-pad (Touch Layout editor): circled DualShock 2 style — dark
  circular base, four separate grey directional pieces with gaps,
  angled inner corners, center dip. No white plus. DuoKit's in-game
  pad is closed-framework and keeps its own D-pad drawing.
- L3/R3: editor controls (draggable, persisted like the rest) plus
  real in-game buttons in a pass-through window above the game at
  the editor positions, writing NFSDUO04 buttons bits 1 (L3) and
  2 (R3), re-asserted per frame while held. Hidden with touch
  controls. Rage = hold both.
- Finger look (Settings row, default On, value Swipe/Off,
  `GOW.fingerLook`, read live): swipe in the empty middle of the
  screen drives the right stick (NFSDUO04 rightStick, owned while
  swiping, 90pt = full deflection); release recenters and hands
  the stick back. Edge controls keep their touches; the recognizer
  never cancels touches. Left stick stays movement.
- Settings now 9 rows (Finger look after Touch controls); row pitch
  tightened so all rows + note fit both orientations, no overlap.
- Not device-verified yet: L3/R3 bits vs DuoKit button rewrites,
  finger-look feel/sensitivity and camera direction, landscape
  lock against DuoKit/SDL controllers, editor D-pad on device.

## Finger look removes right stick, editor landscape-only (2026-12-21 night)

- Finger look On removes the right joystick everywhere: hidden in
  the Touch Layout editor (top bar says so; R3 stays for rage) and
  in game, where the shell hides DuoKit's rightmost DKStick view
  (~4x/sec re-assert, since DuoKit may unhide/rebuild its pad) and
  disables its touches. Left stick stays for movement. Finger look
  Off brings the stick back in the editor at its saved position and
  unhides exactly the in-game stick the shell hid. Swipe area now
  also covers the removed stick's lower-right zone, below the face
  buttons. (DuoKit also has an undocumented DK5.look switch; not
  used, to avoid double-driving the right stick.)
- Touch Layout is landscape only, no portrait layout: opening it
  from portrait forces the phone horizontal (landscape orientation
  mask + scene geometry request) and the editor is revealed only
  once rotated; portrait touch defaults deleted. Closing returns
  to the start menu without forcing portrait; the menu itself
  still supports portrait + landscape.
- Gameplay stays locked horizontal for the whole session
  (CONTINUE lock + presented-menu patching, unchanged); the
  L3/R3/finger-look extras window root VC is landscape-only too.
- Not device-verified yet: DKStick hiding against DuoKit pad
  rebuilds, forced rotation from portrait into the editor.

## D-pad pieces only, tighter face buttons, opacity/size (2026-12-21 night)

- D-pad: circle behind the buttons removed everywhere we control.
  Editor draws only the four DualShock 2 directional pieces (gaps,
  angled inner corners, center dip). In game the shell clears
  DKDPad's backing and hides any full-size circular base layer,
  keeping the pieces (if DuoKit draws the base in drawRect instead
  of a sublayer, that part needs a device screenshot to confirm).
- Face buttons closer together like a DualShock diamond: editor
  defaults triangle/square/circle/cross at ~56pt center offset
  (was spread to the screen edges); in game the DKFaceButtons
  cluster gets an extra 0.85 scale on top of the size setting so
  the four shape buttons sit tight. R3 default moved clear of cross.
- Opacity + Size settings: sliders in the Touch Layout bottom bar
  (second row, live preview; launcher Settings panel is full at
  9 rows, and the Touch controls row now reads the opacity %).
  - Opacity `GOW.controlOpacity`, 15-100%, **default 35%** — pretty
    transparent out of the box so the game shows through.
  - Size `GOW.controlSize`, 70-130%, default 100%.
  - Editor preview matches: container alpha = opacity (dimmed
    further while hidden), every control scaled by size.
  - In game, read live ~4x/sec: DKDPad / DKFaceButtons / DKStick /
    DKPadButton views get alpha = opacity and transform scale =
    size around their own centers (never the whole DKPadView, so
    positions don't move); L3/R3 buttons fade and resize too.
    Reset restores positions + 35% opacity + 100% size.
- Not device-verified yet: DuoKit pad view classes/alpha/transform
  against pad rebuilds and press animations, DKDPad base-layer
  hiding, slider layout on device.

## Controls not popping up in gameplay fix (2026-12-21 night)

- Root cause found by disassembling the DuoKit framework binary:
  `DK5.touchMode` enum is 0 = Auto (pad hides itself when a
  controller is connected), 1 = Always On, 2 = Hidden, and DuoKit's
  registered default is 0/Auto. The shell previously wrote 0 for
  hidden and never pinned the mode on launch, so gameplay could end
  up with no controls at all.
- Fix: shell pins `DK5.touchMode` from `GOW.touchHidden` (shown = 1
  Always On, hidden = 2) in applySettings and again at handover;
  `setTouchHidden:` writes 2/1, never 0.
- Belt and braces in game: the ~4x/sec pad-style pass now also
  unhides the `DKTouchView` pad container (alpha 1, brought to
  front) and every DKDPad/DKFaceButtons/DKStick/DKPadButton when
  controls are shown (finger-look right stick still removed after).
- L3/R3 + finger-look extras install now retries for ~30 s if no
  window exists yet instead of giving up for the session, and the
  extras window is re-shown if anything hid it.
- Not device-verified yet: pad appearance on device after rerun.

## Own overlay replaces DuoKit pad (2026-12-21 late)

Title screenshot after `8957bd7d` still showed no controls at all —
no DuoKit pad and no L3/R3 extras. The shell now draws/handles the
full PS2 pad itself (`GowOverlayView` in a pass-through window at
level 500): L2/L1/R1/R2, D-pad pieces (no circle), left stick,
tight face diamond, SELECT/START, L3/R3, right stick or finger-look
swipe (right stick removed while finger look on). Editor positions,
opacity (35% default, borders/glyphs floored at 55% alpha so they
show over bright gameplay) and size apply live. Input writes
NFSDUO04 directly (buttons 0x08 PS2 bit order, leftStick 0x0C,
rightStick 0x18). DuoKit pad pinned hidden (`DK5.touchMode = 2`)
and its pad views hidden 4x/sec so it cannot double up or block
touches. One-time `GOW.ownOverlayV1` migration resets
`GOW.touchHidden` to shown so a stale hidden state cannot leave
gameplay with no controls; the switch can hide them again after.

## Screenshot cross-pad style, no right stick (2026-12-21 late)

User: "go back to this for controls" (screenshot) + "Remove right
stick, L3 R3 present." Editor and in-game own overlay now match the
screenshot: single top bar (`< Touch Layout`, Opacity 70% and Size
100% label/value/slider groups with red/white tracks, Reset, PS2
pad, red Done), L2/L1/R1/R2 pills, one cross D-pad (black plus,
thin white outline, white triangle arrows, held arm lightens),
ring left stick (outer ring, inner ring, dark knob ring following
the finger), triangle/square/circle/cross circles in a diamond
(selected control gets the red ring, cross by default), hint pill
"Drag to move • pinch to resize" above SELECT/START pills, pinch
actually resizes. No right stick anywhere: finger-look swipe
always drives the camera (middle + removed-stick zone; controls
win touches). L3/R3 pills present below-left/right (rage = hold
both). PS2 pad button toggles show/hide (dims while hidden);
launcher Touch controls switch still works. Editor positions are
full-frame normalized, identical to the overlay, so editor matches
gameplay. One-time `GOW.crossPadV1` migration clears saved
positions and restores Opacity 70% / Size 100% / shown / finger
look; Reset does the same. Own-overlay NFSDUO04 input unchanged
(buttons 0x08, sticks 0x0C/0x18, DuoKit pad pinned hidden).
Preview: your_files/gow-ui6-crosspad-no-rstick.png. Not CI/device
verified until rerun + install.

## Controls appear at CONTINUE (2026-12-22)

User: controls still did not appear; make them appear once pressing
CONTINUE. The own overlay previously installed 0.5s after DuoKit
handover into its own level-500 window, which never showed on
device. Now: pressing CONTINUE forces `GOW.touchHidden` shown and
installs the overlay synchronously (before rotation/handover and
again before/after DuoKit startMenu and auto-Play). The overlay is
a pass-through subview of the real game window (same path as the
FPS HUD; hit testing returns the overlay only on controls / the
finger-look zone), starting in the shell window and moved by a
per-frame watchdog into the key/visible game window whenever
DuoKit swaps windows, re-shown/re-framed/redrawn there. The
level-500 extras window remains only as a no-window fallback.
`Documents/GOW.log` (fresh every boot) records CONTINUE, install,
and which window the overlay landed in, for device diagnosis.
Screenshot cross-pad style, no right stick, L3/R3, and NFSDUO04
input unchanged. Not CI/device verified until rerun + install.
