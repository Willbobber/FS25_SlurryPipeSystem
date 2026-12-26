# SPS — New in 1.0.2.3

What was added in 1.0.2.3 and how to use it. The full list is in `RELEASE_NOTES_V1.0.2.3.md`.

## 1. Water tanks with a hose fitting

Five placeables in the shop. Each has an 80 mm fitting with a ball valve; a tanker's water hose plugs onto it.

| Tank | What it does |
|---|---|
| Water Tank (Small, Storage, SPS) | Holds your own water. Loads and unloads. |
| Water Tank (Large, Storage, SPS) | The same, larger. |
| Water Tank (Small, Paid Supply, SPS) | Sells water. Loads only. |
| Water Tank (Large, Paid Supply, SPS) | The same, larger. |
| Wind Pump (Free Water, SPS) | Free water. Loads only. |

**Storage tanks**

1. Plug the hose between the tank and the tanker.
2. Open the valve at both ends (R at each fitting, or its click point).
3. With the pump off the water runs by gravity from the higher level to the lower one, either way.
4. To pump: choose Load or Unload at the tanker's control spot (Y), then start the pump (B).

**Paid supply tanks and the wind pump**

1. Plug the hose in and open both valves.
2. Water runs into the tanker like a tap. Each litre is paid at the tank's price; the wind pump is free.
3. Close a valve to stop.

Water only. Pumping anything else into a tank is refused.

## 2. Filling a water trough

No fitting is needed on the trough. Either:

- **Park the tanker's valve over the trough** and open it. The water falls into the trough.
- **Plug a pipe onto the tanker**, lay its free end in the trough (or hold it over it) and open the valve.
- **Fit the Water Spill Pipe** (shop: slurry tools) onto the tanker's coupler. It moves the outlet out from the
  side of the tanker, so the tanker does not have to be so close. It also fits the free end of a slurry pipe.

It runs by gravity; the pump is not needed. It stops when the trough is full. It works on any water fill point,
on any map or mod. Water only.

With "Pipe leakage" on, water that misses the trough lands on the ground as before.

## 3. Doors and pipes

A building's door or gate will not close while a pipe is lying in its trigger. The warning is "Pipe in the way".
Move the pipe out of the doorway and the door closes as normal.

## 4. Kotte FRC 65 SPS pipe hangers

- The four hanger rows start folded in.
- Fold a row out with its Interactive Control click point at the front of the rail. Without Interactive Control,
  stowing a pipe folds the row out by itself.
- A folded row takes no pipe. A row holding a pipe does not fold in.
- Each rail holds two 4 m pipes on the bottom row, and on the top row either two 4 m pipes or two 6 m pipes.
  A 4 m pipe is never put on a place that holds a 6 m pipe.

## 5. Interactive Control click points

Only when FS25_interactiveControl is installed.

- **Tankers**: hand clamp and valve of each coupler on the Kaweco Profi II SPS, Farmtech Supercis 800, Kotte TSA
  SPS, Kotte FRC 65 SPS and Amazone UX 5201 Super SPS. The clamp and the valve are worked separately.
- **Sprayers**: "Add an IBC".
- **Buildings**: the clamp and valve of a slurry store coupler, the ball valve of a milk or water fitting, the
  valve of the fert / herb silo. SPS adds these by itself to every fitting from its connector library.

Where a click point works a valve, the key prompt for that valve is hidden.

## 6. Sprayer fittings with bought pipes

With bought pipes, the handle on a sprayer's or a liquid tank's fitting is a hand valve: plug the pipe in, then
open the valve (R at the fitting, or its click point). Nothing flows with it shut. In original pipe mode the
handle still follows the connection.

"Add an IBC" with bought pipes only sets the IBC down; plug its hose in by hand.

## 7. Other mods' containers

- **IBCs**: an IBC from another mod that holds a sprayer liquid gets the hose option. No list, nothing to set up.
- **Bottles and canisters**: a hand-carried container that holds a chemical SPS knows, and has no pour point of
  its own, can be poured into a chem bowl by hand. Small ones pour slowly so they do not empty in one go. Mixing,
  the dose stop and rinsing work as with the SPS tubs. The other mod's prices and sizes are left as they are.

## 8. Water with Chem Mixing off

- A fert / herb sprayer's tank takes water with the setting on or off.
- With it off, a hose between a bowser or tanker and a sprayer moves water only. Anything else stops with a
  warning.

## 9. For modders

Detail in README 03 (placeables) and README 01 (vehicles).

| Attribute | Where | What it does |
|---|---|---|
| `<waterTankSystem>` | silo, silo extension, buying station | Hose fitting on a water tank (README 03, 10C) |
| `valve="false"` | milk / water fitting on a building | Fitting with no valve: open while a pipe is plugged in |
| `doorAnimatedObjectSaveId`, `doorPipeRule` | milk / water fitting on a building | Names a door of the building for the door rule (README 03, 10D) |
| `animated="true"` | `<hideNodes><node>` | Keeps a part hidden that the building's own animation switches on, and shows the SPS parts with it (README 03, 5) |
| `position="N"` | `<placement>` in a vehicle's `<pipeHolder>` | Which place on the rail the slot uses, when the number in its name does not say |
