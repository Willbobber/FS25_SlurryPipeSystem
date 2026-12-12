# SPS — New in 1.0.2.1

What was added to the fertiliser / herbicide side in 1.0.2.1, and how to use it. The slurry tanker
changes (Interactive Control, gravity-flow sound, top fill gate) are in README 01; the full list is
in `RELEASE_NOTES_V1.0.2.1.md`.

## 1. Keys

| Key | Action | Where |
|---|---|---|
| R | Fill the tub in your hands | Within 2.5 m of an IBC |
| R | Open / close the hand valve | At the fert / herb silo's coupler (bought pipes) |
| B | Start / stop filling an IBC | At the fert / herb silo's coupler |
| Ctrl+R | Remove an empty IBC or hand tub | Standing at it |
| Ctrl+B | "Fill to": step through the set amounts | Sprayer pump control, silo coupler |
| Ctrl+T | "Fill to": type an amount | Sprayer pump control, silo coupler |
| Shift+Y | Dosing bowser: next source | Bowser control node |

Every key can be changed in the game's controls menu.

## 2. Fill a hand tub from an IBC

1. Pick up a hand tub (a hand-carried tub, canister or fuel can).
2. Stand within 2.5 m of an IBC.
3. Press **R** ("Fill <tub> from <IBC>"). The tub fills in your hands; R again stops it.

The IBC must hold a product the tub accepts. If nothing can be filled, R says why: the IBC is empty,
the tub is full, or the tub cannot take that product.

Hand tubs need no set-up: SPS picks them up by itself.

## 3. Fill an IBC from the fert / herb silo

1. Pipe the silo's coupler to an IBC.
2. With bought pipes, open the silo's hand valve (section 5).
3. Press **B** at the silo's coupler ("Fill <IBC> (<product>)"). B again stops it.

The product is the silo's selected tank. The fill stops by itself when the IBC is full, the silo tank
is empty, or the "Fill to" level is reached. An IBC cannot be filled from a buying station.

## 4. "Fill to" amount

When loading a sprayer through a pipe, or filling an IBC from the silo, you can choose the level the
tank is filled **to**. The prompt reads "Fill to: Full" until you set one.

- **Ctrl+B** steps through set amounts (100, 250, 500, 750, 1000, 1500, 2000, 3000, 5000 l and up),
  then back to Full. Only amounts above what is already in the tank and below its size are offered.
- **Ctrl+T** opens a box to type the litres. Empty, 0, or the tank's size and above mean Full. An
  amount at or below what is already in the tank is refused with a message.

Start the flow as usual (B). It stops by itself at that level. The amount goes back to **Full**
whenever the flow stops, so it has to be set again for the next load.

On a sprayer the prompt shows while a pipe is connected and the pump control is set to load. It
applies to whatever the sprayer is loading from: an IBC, a silo, a tanker or a dosing bowser.

## 5. Hand valve on the fert / herb silo (bought pipes)

With the physical (bought) pipes, the valve on the silo's coupler is worked by hand:

- Plugging a pipe in does not open it.
- **R** at the coupler opens and closes it.
- Nothing flows while it is shut: "Open the valve at the silo first".
- The pipe cannot be unplugged while it is open.
- Its state is saved with the game.

While the valve prompt shows at the coupler, the silo's tank switch is on **Shift+Y** there; at the
tank switch's own spot it stays on R.

In the original pipe system nothing changes: the handle follows the hose connection.

**Modders:** `manualValve="true"` on a `<sprayerPipeCoupling>` of a placeable gives any coupler this
behaviour. See README 03.

## 6. Remove empty IBCs and hand tubs

Stand at an empty IBC or hand tub and press **Ctrl+R** ("Remove empty ..."). The game asks first; the
container is not refunded.

Two settings decide what happens to empties by themselves:

- **IBC Persists When Empty** — Yes: emptied IBCs stay on the map. No (default): they disappear.
- **Hand Tubs Persist When Empty** — Yes: emptied hand tubs stay on the map. No (default): they
  disappear.

## 7. Dosing bowser

A dosing bowser is a water bowser that carries chemical IBCs and mixes on the way out to the sprayer.
The chemical never goes into the bowser's tank. SPS ships support for the **Bailey Bowser**
(FS25_BaileyBowser, a separate mod); its files are not changed.

Its fittings each have one job:

| Fitting | Job |
|---|---|
| IBC 1, IBC 2 | One IBC each. The fitting's valve turns that IBC on and off. |
| Water in | Water into the tank only (at a washout station it also drains the tank). |
| To sprayer | Out to a sprayer only. The sprayer's own B / Y run the flow. |

**Source (Shift+Y at the control node)** chooses what the sprayer gets:

- **Water** (default) — plain water from the tank.
- **IBC n: <contents>** — that IBC alone, with no tank water. Its line valve must be open.
- **Auto mix: <chemical> + water** — concentrate from the IBCs and water from the tank at the "Chem mix
  ratio" setting. Every open IBC of that chemical gives the same amount; when one runs dry the other
  carries on.

A source that cannot deliver (valve shut, IBC missing or empty, no water to mix with) stops the fill
with a warning. It never falls back to plain water.

The bowser works in both pipe systems. With bought pipes, plug a pipe from each IBC fitting to an IBC.
In the original system, R at each fitting connects it to the nearest free IBC in reach.

The bowser does not refill with no pipe connected.

**Modders:** `role="CHEM"`, `role="WATER"` or `role="OUT"` on each `<liquidPipeCoupling>` of a vehicle's
`<liquidPipeSystem>` makes it a dosing vehicle. Every fitting of such a vehicle needs a role.
