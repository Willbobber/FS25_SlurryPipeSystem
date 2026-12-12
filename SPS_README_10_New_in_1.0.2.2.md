# SPS — New in 1.0.2.2

What was added in 1.0.2.2 and how to use it. The full list is in `RELEASE_NOTES_V1.0.2.2.md`.

## 1. Keys at a sprayer's control spot

| Key | Action | When |
|---|---|---|
| R | Connect / disconnect the pipe (hold: add an IBC) | Always |
| B | Flow valve open / shut | Pipe connected |
| Y | Direction: fill main tank, fill rinse tank, empty | Pipe connected, valve shut |
| X | Chem bowl lid / chem bowl | Sprayers with a chem bowl |
| Left Alt + L | "Fill to" amount, next preset. With the bowl open: "Chemical to add" | Loading, or bowl open |
| Left Alt + K | Type the amount | Loading, or bowl open |
| Left Alt + C | Mix calculator | Chem Mixing on |
| Left Alt + O | Washout start / stop | Chem Mixing on |
| Left Alt + E | Remove an empty IBC / hand tub | Next to an empty one |

Every key can be changed in the controls menu. A profile that saved the older Ctrl keys keeps them until rebound.

## 2. Mix calculator

Left Alt + C at the sprayer with Chem Mixing on.

1. Pick the ratio and the amount of spray, or press **Full tank**.
2. The chemical and water rows follow. Any row can be changed; the others follow it.
3. **Set up sprayer** sets the chemical dose and the water dose.
4. Pour the chemical into the bowl and load the water in either order. Each stops at its dose.

The field strength is still judged against the ratio in the SPS settings; the popup says so when another ratio
is picked.

## 3. Hardi Mega 1200L SPS

- **Chem bowl**: open the lid (X), pour the chemical in, close the lid.
- **Rinse tank**: the direction key steps fill main tank, fill rinse tank, empty.
- **Hand lance**: take it from its holder at the side of the machine. It uses rinse tank water.
- **Valve panel**: the levers show what the sprayer is doing. Nothing has to be set by hand.

With **Interactive Control** installed the panel has click points: flow valve, direction, tank to fill, front
tank, washout, hand lance valve, mix calculator and the chem bowl lid. Two of them are switches the player must
set:

- **Front tank**: a front tank only works with the sprayer while this is on. It starts off.
- **Hand lance valve**: the lance only sprays while this is on. It is off again after loading a savegame.

## 4. 5 L chem bottle

Shop: pallets, fertiliser / herbicide. Options: herbicide, liquid fertiliser, empty.

- Carry it like any hand tub.
- Hold it over an open chem bowl or a tank's filler and it pours by itself, 1 litre a second.
- Hold it next to an IBC or another hand tub and press R to fill it.
- The label shows the product inside: the product's own icon and a colour strip. An empty bottle shows neither.

## 5. For modders

- Interactive Control functions for a sprayer: `SPS_SPRAYER_FLOW`, `SPS_SPRAYER_DIRECTION`,
  `SPS_SPRAYER_FILL_TANK`, `SPS_SPRAYER_WASHOUT`, `SPS_SPRAYER_LANCE`, `SPS_SPRAYER_MIX_CALC`,
  `SPS_TOGGLE_ANIMATION_CONTROL`. Use them like any Interactive Control function:
  `<function name="SPS_SPRAYER_FLOW"/>`.
- `<valvePanel>` inside `<sprayerPipeSystem>`: `<switch animation positions rest label/>` and
  `<job name needs/>`. Job names: SPRAY, FLOW, FILL, RINSEFILL, EMPTY, WASHOUT, CHEM, CANRINSE, FRONTTANK, LANCE.
  A lever that has an Interactive Control controller is left to the player; every other lever follows the jobs.
  The Hardi Mega 1200L XML is the worked example.
- `<handLance holderIndex fillUnitIndex litersPerSecond hideNode valveClick/>` ties a `<handToolHolders>`
  lance to a tank.
- A store leak respects the coupling's `headHeightNodeName`.
