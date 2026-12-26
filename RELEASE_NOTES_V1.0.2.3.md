# FS25_SlurryPipeSystem — Release V1.0.2.3

Additions and fixes since V1.0.2.2. Existing savegames load unchanged.

## Added

- **Water tanks with a hose fitting** (shop: silos / water): five placeables. Small and large **storage** tanks load
  and unload by pipe, and run by gravity with both valves open. Small and large **paid supply** tanks and the
  **wind pump** work as a tap: both valves open and water runs into the tanker (paid at the tank's price, free
  on the wind pump). See README 11.
- **Fill a water trough from a tanker**: park the tanker's open valve over the trough, or lay the free end of a
  pipe in it, and the water runs in. Works on any water fill point, on any map or mod. See README 11.
- **Water Spill Pipe** (shop: slurry tools): a short spout that plugs onto a tanker's coupler and moves the outlet
  away from the side of the tanker, to reach over a trough.
- **Doors do not close on a pipe**: a building's door or gate will not close while a pipe is lying in its
  trigger ("Pipe in the way").
- **Kotte FRC 65 SPS pipe hangers**: the hanger rows fold in and out (they start folded). A row takes pipes only
  when folded out, a row holding a pipe does not fold in, and the state is saved.
- **Interactive Control** (only when FS25_interactiveControl is installed):
  - hand clamp and valve click points on the Kaweco Profi II SPS, Farmtech Supercis 800, Kotte TSA SPS, Kotte
    FRC 65 SPS and Amazone UX 5201 Super SPS;
  - an "Add an IBC" click point on the sprayers;
  - click points on buildings: the clamp and valve of a slurry store coupler, the ball valve of a milk / water
    fitting, the valve of the fert / herb silo. SPS adds these by itself to every fitting from its connector
    library, on buildings and on vehicles that have no click points of their own.
  - Functions for modders: `SPS_COUPLER_CLAMP`, `SPS_COUPLER_VALVE`, `SPS_PIPE_HANGERS`, `SPS_LIQUID_VALVE`,
    `SPS_SILO_VALVE`. See README 03 section 10B.
- **Other mods' IBCs are recognised automatically**: an IBC from another mod that holds a sprayer liquid gets the
  hose option without being on a list.
- **Other mods' chemical bottles and canisters pour by hand**: a hand-carried container holding a chemical SPS
  knows, with no pour point of its own, gets one when it loads (for example the Field Health bottles and
  canisters). The other mod's prices and sizes are not changed.
- **Goat milk** is accepted on the milk lane, and a milk fitting now works on a building whose milk tank is a
  silo-type storage.
- **Danish** texts (thanks to Plys1969).
- **Precision Farming** data on the SPS copies of the Amazone UX 5201 Super, Hardi Mega 1200L and Kaweco Profi II.

## Changed

- **Sprayer fittings are hand valves with bought pipes**: the handle on a sprayer's or liquid tank's fitting is
  opened and closed by hand (R, or its click point), not by plugging the pipe in. Original pipe mode is unchanged.
- **"Add an IBC" with bought pipes** only sets the IBC down; the pipe is plugged in by hand.
- **Water with Chem Mixing off**: a fert / herb sprayer's tank takes water whatever the setting. With Chem Mixing
  off, a hose between a bowser or tanker and a sprayer moves water only, and says so.
- **A store's lid and a bought pipe**: on a store whose coupler is under a lid, a bought pipe connects only with
  the lid open, and the lid cannot be closed while the pipe is on.

## Fixed

- **PTO Slurry Pump moved the litres but not the thickness and crust** (issue 48): slurry pumped through the
  standalone pump now keeps its thickness and crust and is blended into the receiving tank, as on a direct fill.
- **No milk from the Rudolf Hormann cow barns with bought pipes**: their milk fitting has no valve, and SPS waited
  for one to be opened.
- **Kotte FRC 65 SPS rack**: a 4 m pipe could be stowed on a place already holding a 6 m pipe.
- **MoreRealistic**: vehicles whose XML that mod replaces now find their SPS set-up.
- **Pump tanker with an open, bare coupler** now pours by gravity like the other tankers.
- **Multiplayer**: a building with a milk fitting and a water fitting could open the wrong one for other players.
- **Rinse tank**: a wrong rinse tank entry removed from 14 sprayer set-ups that have no water tank on that unit.
- **Log**: two harmless lines at load removed (the fert / herb silo's file path, the Amazone UX 5201 Super's
  fitting handle).

## For modders

New optional attributes; README 03 has the detail.

- `<waterTankSystem>` on a silo, silo extension or buying station that holds water (section 10C).
- `valve="false"` on a building's milk / water fitting that has no valve: it counts as open while a pipe is
  plugged in (section 10C note).
- `doorAnimatedObjectSaveId` / `doorPipeRule` on a milk / water fitting: names a door of the same building
  (section 10D).
- `<hideNodes><node name="..." animated="true"/>` for a part the building's own animation keeps switching on
  (section 5).
- `<placement position="N"/>` on a vehicle's pipe rack slot, when two slots share one place on the rail
  (README 01).
