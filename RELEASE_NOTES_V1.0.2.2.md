# FS25_SlurryPipeSystem — Release V1.0.2.2

Additions and fixes since V1.0.2.1. Existing savegames load unchanged.

## Added

- **Hardi Mega 1200L SPS** (shop: sprayers): the base game Hardi Mega 1200L built for SPS, with a chem bowl
  under a lid, a rinse tank, a hand lance and a valve panel whose levers move with what the sprayer is doing.
  See README 10.
- **Sprayer mix calculator** (Left Alt + C at a sprayer's control spot, Chem Mixing on): pick the ratio and the
  amount of spray, it works out the chemical and the water and sets both as doses. "Full tank" fills the rows
  for a full tank.
- **Chemical dose**: with the chem bowl open, the two "Fill to" keys set "Chemical to add". A hand pour into
  the bowl stops at that amount.
- **Water dose**: set by the mix calculator. Water into the sprayer, by pipe or by hand, stops at that amount.
- **5 L chem bottle** (shop: pallets, fertiliser / herbicide): a hand-held bottle sold full of herbicide, full
  of liquid fertiliser, or empty. It takes every sprayer liquid, pours into a chem bowl when held over it, and
  its label shows the product inside.
- **Fill a hand tub from another hand tub**: hold a tub, stand next to a full one and press R (the same prompt
  as filling from an IBC).
- **Hand lance** (Hardi Mega 1200L): take the lance from its holder and wash with it; it uses water from the
  rinse tank.
- **Interactive Control** (only when FS25_interactiveControl is installed): click points for a sprayer's flow
  valve, direction, tank to fill, washout, hand lance valve, mix calculator and chem bowl lid. Functions for
  modders: `SPS_SPRAYER_FLOW`, `SPS_SPRAYER_DIRECTION`, `SPS_SPRAYER_FILL_TANK`, `SPS_SPRAYER_WASHOUT`,
  `SPS_SPRAYER_LANCE`, `SPS_SPRAYER_MIX_CALC`, `SPS_TOGGLE_ANIMATION_CONTROL`.

## Changed

- **On-foot keys no longer use Ctrl** (Ctrl is crouch). New defaults: washout Left Alt + O, "Fill to" Left Alt + L,
  type an amount Left Alt + K, mix calculator Left Alt + C, remove an empty IBC / tub Left Alt + E. A savegame
  profile that already has these keys saved keeps its old keys until they are rebound in the controls menu.

## Fixed

- **A store's open valve leaked while the slurry was below the coupler**: a store with a head height node now
  only leaks, and only shows the leak stream, while the slurry surface is above that node.
- **Leak puddle hanging in the air** above an open store valve: the puddle no longer lands on the coupler's own
  handles.
- **Leak puddle hanging over the edge of a small concrete base**: a base smaller than the puddle is ignored and
  the puddle lies on the ground.
- **Script error every frame** when a pump with no tank of its own (added by another mod) was piped to a store
  with its valve open.
- **No stream at a store's inlet** while such a pump filled the store.

## Notes

- The mix calculator's texts and the Interactive Control click point texts are English in every language for
  now.
- Chemical and water doses are not sent to a player who joins a multiplayer game while a dose is set; they see
  "No limit" until it is set again.
