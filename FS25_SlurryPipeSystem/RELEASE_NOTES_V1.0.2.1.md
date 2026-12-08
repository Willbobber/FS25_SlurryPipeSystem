# FS25_SlurryPipeSystem — Release V1.0.2.1

Fixes and small additions since V1.0.2.0. Existing savegames load unchanged.

## Added

- **Fill a hand tub from an IBC**: hold a hand tub, stand within 2.5 m of an IBC holding a product the tub
  accepts and press R. If it will not fill, a message says why (IBC empty, tub full, wrong product).
- **Fill an IBC from the fert / herb silo**: pipe the silo to an IBC and press B at the silo coupler. B again
  stops it; it stops by itself when the IBC is full or the silo tank is empty.
- **"Fill to" amount**: when loading a sprayer, or filling an IBC from the silo, choose the level to stop at.
  Ctrl+B steps through set amounts, Ctrl+T opens a box to type the litres. The flow stops by itself at that
  level and the amount returns to Full after every fill.
- **Hand valve on the fert / herb silo** (bought pipes only): the silo's valve no longer opens when a pipe is
  plugged in. Press R at the coupler to open or close it. Nothing flows while it is shut, the pipe cannot be
  unplugged while it is open, and its state is saved. Modders: `manualValve="true"` on a
  `<sprayerPipeCoupling>`, see README 03.
- **Remove empty IBCs and hand tubs**: Ctrl+R next to an empty one. A setting keeps empties instead.
- **Hand tubs** are picked up by SPS automatically.
- **Dosing bowser**: a source selector (water, one IBC, or automatic), and its IBC lines now also work in
  original pipe mode.
- **Interactive Control support** (only when FS25_interactiveControl is installed): the pump, direction,
  flow valve and spreader valve can be put on Interactive Control click points. See README 01,
  section 12B.
- **Gravity-flow sound**: slurry leaving a tanker without its pump (gravity unloading, a leak, stored
  pressure easing off) now plays a liquid-pouring sound instead of the pump sound. A tanker can carry its
  own with `<sounds><gravityFlow .../></sounds>` in its SPS config.
- **`<pump allowCoverInPressure="true"/>`** (default false): the top fill may open in either pump mode.
- HUD pressure reads to two decimals (`-0.94`, `+1.5`, `0`), with `+` on the pressure side.

## Fixed

- A hand tub no longer drops out of the player's hands as it fills, and its carried weight is correct.
- The dosing bowser no longer refills with no pipe connected.
- The water cage is hidden in the shop in original pipe mode (it is only used with bought pipes).
- **Top fill** could be opened in pressure mode on tankers whose fold animation is the SPS changeover
  lever. It now opens in the mode the tanker's own cover limits allow, closes on the switch to
  pressure, and the warning names the pump mode needed.
- The **fold key** no longer shows in the help menu when SPS drives the fold animation.
- **Spreader HUD** always said "Vacuum": it now reads Vacuum or Pressure.
- **Two-mode bars** (splash plate / dribble bar): the HUD outlet cells show only the outlets in use,
  and keep that set while the bar is lifted.
- **"Direction is zero"** error spam while a leak ran from a zero-scaled or degenerate node.
- The **pump sound** no longer plays during gravity unloading or a leak.
- **Dribble bar couplers** (`<attachedCouplers>`): the leak stream shows at the bar's coupler, an open
  bar coupler vents the tanker's vacuum and stops it building, and the discharge sound follows the
  tanker's pump.
- **Multiplayer**: clients now show the exact held pressure (e.g. -0.94) instead of the last 0.1 step.

## Keys

| Key | Action |
|---|---|
| R | Fill the held tub / open or close the silo hand valve |
| B | Start or stop filling an IBC from the silo |
| Ctrl+R | Remove an empty IBC or hand tub |
| Ctrl+B | "Fill to": set amounts |
| Ctrl+T | "Fill to": type an amount |

All can be changed in the controls menu.

## Documentation

- README 01: `<attachedCouplers>`, outlets in play, fold key and cover gate, gravity sound,
  `allowCoverInPressure`, new section 12B Interactive Control.
- README 06 (leaks) and the Slurry Guide (HUD) updated.
- New README 09: tub and IBC filling, "Fill to" amount, the silo hand valve, removing empties and the
  dosing bowser. README 03: `manualValve`.
