-- FS25_SlurryPipeSystem 
-- Author: Oscar Mods 
-- Version: 1.0.1.11

-- SlurryPipeManager.lua
-- FS25_SlurryPipeSystem

-- ---------------------------------------------------------------------------
-- Constants
-- ---------------------------------------------------------------------------

SPS_DIRECTION_FILL      = 0
SPS_DIRECTION_DISCHARGE = 1

SPS_SPRAYER_DIRECTION_FILL      = 0
SPS_SPRAYER_DIRECTION_DISCHARGE = 1

SPS_TIP_TYPE_OPEN_PIT        = "OPEN_PIT"
SPS_TIP_TYPE_RUBBER_BOOT     = "RUBBER_BOOT"
SPS_TIP_TYPE_RUBBER_BOOT_PIT = "RUBBER_BOOT_PIT"

SPS_VALVE_TYPE_HYDRAULIC = "HYDRAULIC"
SPS_VALVE_TYPE_MANUAL    = "MANUAL"
SPS_VALVE_TYPE_NONE      = "NONE"

-- [SPS 1.0.0.9.26] Source-entry type tag for buying-station placeables
-- (vanilla placeable type "buyingStation", e.g. buyable liquid manure wells).
-- String-typed like "FILL_UNIT_ONLY" so SlurryNodeUtil needs no change.
SPS_SOURCE_TYPE_BUYING_STATION = "BUYING_STATION"
SPS_SOURCE_TYPE_GROUND_SPILL   = "GROUND_SPILL"     -- [SPS 1.0.2.0] free physical pipe end on the ground (leak)

SPS_MAX_CONNECT_DIST    = 5.9   -- max distance (m) at which two couplers can connect
-- [SPS 2026-11-10] ONE rule for connect and drop (William: "connect and stay connected, once and for all"): a pipe connects
-- up to its reach and is dropped only at reach + SPS_REACH_DROP_MARGIN, both measured between the SAME two nodes (the mount
-- nodes, llCouplingGap). Before, the connect gate measured arc apex to arc apex up to exactly the reach and the drop check
-- measured mount to mount above exactly the reach - log 14:06: "couplers 4.0 m apart, reach 4.0 m", twelve drops in 7 s.
SPS_REACH_DROP_MARGIN   = 0.5
SPS_AUTODISCONNECT_DIST = SPS_MAX_CONNECT_DIST + SPS_REACH_DROP_MARGIN   -- slurry couplers: 6.4 m (was 6.0, 0.1 m over the connect range)

SlurryPipeManager = {}
local SlurryPipeManager_mt = Class(SlurryPipeManager)

-- ---------------------------------------------------------------------------
-- Debug logging
-- Flip SlurryPipeManager.DEBUG to true to print [SPS PM] trace lines from every
-- key part of this script; set it to false to silence all logging from this
-- file in one place.
--
-- SlurryPipeManager.log(fmt, ...) checks the flag BEFORE doing any string.format
-- work, and callers pass the format + arguments through (they do not pre-format).
-- That means when DEBUG is false there is no string allocation, so the helper is
-- safe to call from event/lifecycle code. Per-tick / hot-path call sites are
-- additionally wrapped in `if SlurryPipeManager.DEBUG then ... end` and gated on a
-- state change so the loop body is skipped entirely when logging is off and never
-- spams a line every frame when it is on.
-- ---------------------------------------------------------------------------
SlurryPipeManager.DEBUG = false

function SlurryPipeManager.log(fmt, ...)
    if not SlurryPipeManager.DEBUG then return end
    if select("#", ...) > 0 then
        print("[SPS PM] " .. string.format(fmt, ...))
    else
        print("[SPS PM] " .. tostring(fmt))
    end
end

-- ---------------------------------------------------------------------------
-- [SPS SPRAY] Sprayer-issue diagnostic trace.
-- Independent of SlurryPipeManager.DEBUG so the sprayer fill/turn-on path can be
-- traced without the frame-spammy PM log. Flip to true to enable; leave false in
-- normal play. sprayTrace checks the flag BEFORE any string.format work.
-- ---------------------------------------------------------------------------
SlurryPipeManager.SPRAYER_TRACE = false

function SlurryPipeManager.sprayTrace(fmt, ...)
    if not SlurryPipeManager.SPRAYER_TRACE then return end
    if select("#", ...) > 0 then
        print("[SPS SPRAY] " .. string.format(fmt, ...))
    else
        print("[SPS SPRAY] " .. tostring(fmt))
    end
end

-- ---------------------------------------------------------------------------
-- [SPS MP] / miscellaneous diagnostic gate. Every previously-ungated raw
-- print() in this file (MP state sync, FRCDIAG, client-optimistic couplings,
-- embedded pipe effect resolve) now routes through this wrapper so a single
-- flag silences them on release. Pass-through: it forwards its args verbatim to
-- print(), so each call keeps its own "[SPS ...]" prefix. Flip to true to trace.
-- ---------------------------------------------------------------------------
SlurryPipeManager.MP_DEBUG = false
if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SlurryPipeManager 1.0.1.11 loaded") end
-- findOverlappingCoupler: from couplingId
-- _applyPendingCouplerAnimation: couplingId

function SlurryPipeManager.logMP(...)
    if not SlurryPipeManager.MP_DEBUG then return end
    print(...)
end

SlurryPipeManager.FILL_VOLUME_SEARCH_RADIUS = 3.0   -- XZ radius for vehicle fill volume (nurse tank) detection only
SlurryPipeManager.DEFAULT_LITERS_PER_SECOND = 1000

-- Pressure system defaults (overridable per-vehicle via <pressure> in fillPoints.xml).
-- All bar values; build/fall/purge times in seconds.
SlurryPipeManager.DEFAULT_MAX_PRESSURE      = 2.0   -- ±bar ceiling
SlurryPipeManager.DEFAULT_MIN_THRESHOLD     = 0.3   -- bar required before flow can start (consumed in Phase 3)
SlurryPipeManager.DEFAULT_MIN_BUILD_TIME    = 10    -- sec to reach max at a full tank
SlurryPipeManager.DEFAULT_MAX_BUILD_TIME    = 30    -- sec to reach max at an empty tank
SlurryPipeManager.DEFAULT_FALL_TIME_WORKING = 60    -- sec max->0 while fluid is transferring (slow)
SlurryPipeManager.DEFAULT_FALL_TIME_EMPTY   = 30    -- sec max->0 while venting, no transfer (fast)
SlurryPipeManager.DEFAULT_PURGE_TIME        = 10    -- sec to vent from max to 0 on direction flip
SlurryPipeManager.DEFAULT_GRAVITY_FLOW_SCALAR = 0.5 -- backflow/gravity rate as a fraction of base flow when pressure is spent
SlurryPipeManager.DEFAULT_LENGTH_FALLOFF_FLOOR = 0.5 -- min flow fraction at full strap-pipe stretch (1.0 = no falloff)
SlurryPipeManager.BLOCKAGE_CRUST_MIN        = 0.3   -- tanker-carried crust below which only the base (foreign-object) chance applies
-- [SPS 1.0.1.4] Per-row crust thresholds. The blockage model in SPSM_Spreader
-- splits BLOCKAGE_CRUST_MIN into three (macerator / protected outlets /
-- unprotected outlets), and every shipped config sets them per vehicle via
-- <blockageNodes> attributes — but the GLOBAL fallbacks these `or` chains
-- resolve to were never defined. Any config that omits an attribute therefore
-- resolved nil and crashed crustRamp with "attempt to compare number <= nil",
-- repeating every BLOCKAGE_ROLL_INTERVAL while spreading (issue #26, Farmtech
-- Supercis 800: no macerator, so it rightly omits maceratorCrustMin).
-- Values match the convention every shipped config already uses (0.25 / 0.60)
-- and the HUD's risk bands (medium at 0.3, high at 0.6).
SlurryPipeManager.BLOCKAGE_MACERATOR_CRUST_MIN  = 0.25 -- macerator takes the punishment first, so it is exposed earliest
SlurryPipeManager.BLOCKAGE_OUTLET_CRUST_MIN     = 0.60 -- outlets BEHIND a macerator: protected until lumps start getting past it
SlurryPipeManager.BLOCKAGE_OUTLET_CRUST_MIN_RAW = 0.30 -- outlets with NO macerator fitted: unprotected, clog far earlier
SlurryPipeManager.BLOCKAGE_BASE_CHANCE      = 0.0004-- per-roll, per-BAR random clog chance even on clean slurry (wood/debris/foreign object).
                                                    -- [SPS 1.0.1.7] Was 0.0015: at one roll per 6 s that was ~59 % per hour of spreading,
                                                    -- which players read as "blocks for no reason". 0.0004 = ~21 % per hour, ~5 % per load.
SlurryPipeManager.BLOCKAGE_DM_BONUS         = 0.5   -- extra blockage multiplier at the jam point (thick + crusted is worst); 0 = DM has no effect
-- [SPS CRUST v1.0.0.10.2] Crust timing. Both values are ABSOLUTE in-game hours and
-- are deliberately independent of the player's daysPerPeriod setting: crust forms on
-- a physical timescale, not a seasonal one, so these numbers mean the same thing on
-- every save. Both are consumed as a linear rate against the shared monotonic game
-- clock (Environment:getMonotonicHour), so they are timescale-correct and survive
-- sleeping, fast-forward and save/load without drift.
--   grow:  settle += hours / CRUST_GROW_HOURS  * storeCrustGrow
--   mix:   settle -= hours / CRUST_MIX_HOURS   * agitatorCrustMix
SlurryPipeManager.CRUST_GROW_HOURS          = 720.0 -- game hours of no mixing for crust to grow 0 -> 100% (30 in-game days)
-- [SPS 1.0.1.8 PERF] interval (ms) of the server store passes in update (reconcile / crust / sync / agitator scan)
SlurryPipeManager.STORE_TICK_MS = 200
SlurryPipeManager.CRUST_MIX_HOURS           = 2.0   -- game hours of continuous stirring for 100% -> 0% at crustMix="1"
-- Per-vehicle / per-placeable XML multipliers are clamped into this band on read so a
-- typo can never make a store uncrustable or a mixer instantaneous. Higher = faster.
SlurryPipeManager.CRUST_MULT_MIN            = 0.1
SlurryPipeManager.CRUST_MULT_MAX            = 10.0
-- Legacy names retained ONLY so any third-party script still reading them does not
-- index a nil. Nothing inside SPS consumes these any more.
SlurryPipeManager.SETTLE_YEARS_TO_FULL      = 1.0   -- DEPRECATED (superseded by CRUST_GROW_HOURS)
SlurryPipeManager.AGITATION_RATE_MULT       = 1.0   -- DEPRECATED (folded into CRUST_MIX_HOURS)
-- Two-pool slurry model. A store tracks litres of dry matter (solids); liquid is the
-- live (totalFill - solids). The true dry-matter fraction DM = solids/total is mapped
-- onto the 0..1 player-facing thickness gauge: DM_FRESH reads 0%, DM_JAMMED reads 100%.
-- Mixing can only ever bring the gauge down to the DM-derived value (settling removed);
-- if DM itself is past the jam point the only remedy is adding water.
SlurryPipeManager.DM_FRESH                  = 0.06  -- dry-matter fraction shown as 0% on the gauge
SlurryPipeManager.DM_JAMMED                 = 0.15  -- dry-matter fraction shown as 100% (un-pumpable even fully mixed)
SlurryPipeManager.DM_REMOVAL_LIQUID_BIAS    = 1.6   -- liquid leaves at this multiple of its share (>1 = liquid pulled first)
-- [SPS 1.0.0.10.4] Version stamp for the saved two-pool state. Bumped whenever a
-- defect could have left a persisted `solids` value that the current model would
-- never produce, so the loader knows to repair it exactly once.
--   1 = pre-fix. removeFromSource's preferential-liquid draw evaluated
--       (1 - dm) * DM_REMOVAL_LIQUID_BIAS, which for real dry-matter fractions
--       (0.06..0.15) is always >= 1.36 — liquidOut always clamped to the whole
--       draw and NO solids were ever removed by pumping. Every litre ever pumped
--       out of a store left its dry matter behind, so `solids` in these saves is
--       inflated without bound and can sit far above total * DM_JAMMED.
--   2 = solids leave at dm / DM_REMOVAL_LIQUID_BIAS per litre (still under their
--       plain share, so stores still concentrate, but never zero).
SlurryPipeManager.POOL_MODEL_VERSION        = 2
SlurryPipeManager.WARNING_RANGE             = 15    -- metres: blinking flow warnings only show when in-cab or this close on foot
SlurryPipeManager.BLOCKAGE_OUTLET_CHANCE    = 0.0
SlurryPipeManager.BLOCKAGE_MACERATOR_CHANCE = 0.005
SlurryPipeManager.BLOCKAGE_ROLL_INTERVAL    = 6000
SlurryPipeManager.BLOCKAGE_CLEAR_RADIUS     = 0.75

-- Module-level node search — finds all nodes named 'name' under root.
-- Used by registerVehicle and registerPlaceable.
local function spsFindAllInTree(root, name, results)
    local stack = { root }
    while #stack > 0 do
        local node = table.remove(stack)
        if getName(node) == name then
            table.insert(results, node)
        end
        for i = 0, getNumOfChildren(node) - 1 do
            table.insert(stack, getChildAt(node, i))
        end
    end
end

function SlurryPipeManager.new()
    local self = setmetatable({}, SlurryPipeManager_mt)
    self.registeredVehicles    = {}
    self.registeredPlaceables  = {}
    self.sourceEntries         = {}
    self.activeFlows           = {}
    self.rubberBootPortEntries = {}
    self.pipeHolderEntries     = {}   -- [SPS 1.0.1.8] vehicle pipe holders (stow racks for the physical pipes)
    self.dsHolderEntries       = {}   -- [SPS 1.0.1.8] vehicle docking station holders (frame the carried station rides on)
    self.vehicleConfigMap      = {}
    self.placeableConfigMap    = {}
    self.activePipes           = {}   -- pipeId -> { inst, couplingA, couplingB }
    self._nextPipeId           = 1
    self.pendingConnections    = {}   -- saved connections waiting for both couplings to register
    self.pipeChains            = {}   -- active SPSPipeChain instances
    self._chainsByNetId        = {}   -- [SPS MP] netId -> SPSPipeChain (replication key)
    self._nextChainNetId       = 1    -- [SPS MP] server-side netId allocator
    self._dumpedConnections    = {}   -- [SPS MP] client connections already sent an initial state dump
    self.chainTerminusEntries  = {}   -- chain end arcs checked in findOverlappingCoupler
    self.pendingChains              = {}   -- saved chain data waiting for anchor coupling to register
    self.pendingDeployedCouplings   = {}   -- saved deployed couplings waiting for placeable to register
    self.pendingPumpStates          = {}   -- saved per-vehicle pump direction waiting for vehicle to register
    self._pendingCouplerAnims       = {}   -- saved coupler animation states waiting to be applied
    -- [SPS MP] Join-dump connect/valve events that arrived on a client BEFORE the
    -- referenced vehicles finished loading (couplings not yet registered). Drained
    -- by _tryResolveMPPending() via tryResolvePendingConnections() as vehicles register.
    self._pendingMPConnections      = {}
    self._pendingMPValves           = {}
    -- [SPS MP 1.0.1.8] Per-vehicle runtime state (pump / flow valve / direction /
    -- pressure / spreader valve / agitator / blockage / shear bolt) that arrived on a
    -- client BEFORE the vehicle registered. The join dump is sent the frame the
    -- connection becomes ready for events, i.e. before any delayed-loaded vehicle has
    -- finished loading on the joiner, so every such event used to be dropped by the
    -- run() gate and the joiner kept default state until someone re-toggled.
    -- Drained by _tryResolveMPVehicleState() as vehicles register.
    self._pendingMPVehicleState     = {}
    -- [SPS MP] Join-dump chain-terminus bonds (SPSChainConnectEvent) that arrived
    -- before the tanker coupler or the chain was registered on this client. Unlike
    -- direct connects, applyChainConnect used to drop these silently, so a joiner saw
    -- the chain geometry but no end bez / valve. Drained by _tryResolveMPPending too.
    self._pendingMPChainBonds       = {}
    -- [SPS MP] Join-dump chain-state rebuilds whose anchor owner (esp. a store
    -- placeable) had not registered yet on this client. Without this the chain
    -- rebuilds free-standing: segment 1 loses its anchor mount, so its rotation
    -- defaults to 0 (visible twist) and the valve/removal link is missing. Keyed by
    -- netId -> {anchorObject, couplingId, isPlaceable, payload}. Drained in
    -- _tryResolveChainAnchorRebinds() as placeables/vehicles register.
    self._pendingChainAnchorRebinds = {}
    self._chainRebindResolving      = false
    -- [SPS MP] Bez visuals whose creation was skipped because g_spsPipeVisual was
    -- not ready (async i3d load during map start — exactly the window in which a
    -- joining client drains its queued chain bonds). Previously the couplings were
    -- marked connected but the visual was PERMANENTLY dropped; the pipe only
    -- appeared after a manual remove/re-add. Drained in update() once ready.
    self._pendingPipeVisuals        = {}
    -- [SPS MP] Join-dump store crust values whose store placeable had not registered
    -- yet on this client. Drained by _tryResolveMPPending as placeables register.
    self._pendingMPStoreCrust       = {}
    -- [SPS MP] Sprayer pipe connects (SPSSprayerConnectEvent) that arrived before the
    -- sprayer/IBC was registered on this client. A freshly-spawned IBC pallet loads
    -- async, so the spawn's connect broadcast almost always beats it — without a retry
    -- the IBC shows but the pipe never draws. Drained when a sprayer (source) registers.
    self._pendingSprayerConnects    = {}
    self._mpResolving               = false
    self.pipeColors                 = {}   -- {name, r, g, b} loaded from spsColors.xml
    self.currentPipeColorIndex      = 1
    self.currentPipeColor           = { r = 0, g = 0.05, b = 0 }  -- default green until XML loads
    -- Realism settings. realismEnabled is the master: OFF disables ALL of the
    -- below (thickness, crust, blockages, length falloff). featureToggles are the
    -- optional sub-settings, only meaningful while the master is on; each defaults
    -- ON. Store thickening and crust are mandatory (no toggle) so they aren't keyed
    -- here — they ride the master directly. Always gate features via
    -- isFeatureEnabled() rather than reading these fields directly.
    self.realismEnabled             = true
    -- IBC (liquid tank) persistence. false = empty IBCs self-delete (vanilla);
    -- true = they stay on the map. Server-authoritative (deletion is server-side).
    self.ibcPersistWhenEmpty        = false
    self.tubPersistWhenEmpty        = false   -- [SPS 1.0.2.1] hand tubs (SPSM_IBC)
    self.featureToggles = {
        thicknessFlow = true,   -- thick slurry slows fill / discharge / spread
        blockages     = true,   -- spread blockage system (Pass 2)
        lengthFalloff = true,   -- flow drop over strap-pipe length
        chemMixing    = false,   -- [SPS CHEM] realistic sprayer filling (bowl + water); off = vanilla
        chemRatio     = 9,       -- [SPS CHEM 2026-11-05] water parts per part of concentrate (4 / 9 / 19 / 49)
        chemRinses    = 3,       -- [SPS CHEM 2026-11-06] rinses a sprayer washout needs (1 / 2 / 3)
        washoutValveManual = false,   -- [SPS CHEM 2026-11-07] washout station valve: false = automatic, true = by hand at the station
    }
    -- [SPS 1.0.0.9.30] PTO shear bolt master switch (settings menu). Independent
    -- of the realism master; consumed at the SPSShearBolt.update call sites in
    -- SPSM_Pressure. Server-authoritative, synced via SPSSettingsSyncEvent.
    self.shearBoltEnabled           = true
    -- [SPS 1.0.1.8] PIPE MODE (William 2026-10-15). false = the ORIGINAL system: lay / connect / chain
    -- prompts at couplings, sprayers and water/milk lanes; the bought physical pipes are hidden in the
    -- shop. true = PHYSICAL pipes only: every original pipe prompt is off and the shop shows the pipes.
    -- The two never run together. Server-authoritative, synced via SPSSettingsSyncEvent, saved per game.
    self.physicalPipesEnabled       = false
    -- [SPS 1.0.2.0] PIPE DIRT (settings menu, server-authoritative, synced via SPSSettingsSyncEvent, saved per game):
    -- Off = the physical pipes never build dirt (and are cleaned once when switched off); speed = multiplier on the
    -- pipes' dirt rate (SPSHoseItem.getDirtMultiplier). Player report: "the pipes get dirty very quickly".
    self.hoseDirtEnabled            = true
    self.hoseDirtSpeed              = 1.0
    -- [SPS 1.0.2.0] PIPE LEAKAGE (settings menu, server-authoritative, synced, saved): a physical pipe whose free
    -- end lies on the ground counts as connected, so the tanker valve can be opened and the tank runs out onto the
    -- ground, feeding a puddle (SPSSpill). Default OFF.
    self.spillEnabled               = false
    -- true once the host answered the start-up choice (or any mode change was made) in this game;
    -- the start-up dialog (SPSPipeModeDialog) only shows while this is false.
    self.pipeModeChosen             = false
    -- Spreader HUD (top-centre DB readout) — player-configurable, persisted per savegame.
    -- posX/posY nil => centred at top until the player drags it.
    self.hudSettings = {
        enabled = true, image = true,
        fill = true, crust = true, thick = true, risk = true, pump = true,
        scale = 1.0, posX = nil, posY = nil,
        -- [SPS 1.0.1.6] true = the HUD hides together with the help menu (F1
        -- flips GameSettings SHOW_HELP_MENU, PlayerInputComponent.lua:392).
        -- Ships false so existing behaviour is unchanged.
        hideWithHelp = false,
    }
    self._lastMonotonicDay          = nil  -- tracked to detect day transitions
    -- Sprayer system tables (herbicide / fertiliser, bez pipe only)
    self.registeredSprayerVehicles    = {}
    self.registeredSprayerPlaceables  = {}
    self.activeSprayerFlows           = {}
    self.activeSprayerPipes           = {}
    self._nextSprayerPipeId           = 1
    self.sprayerVehicleConfigMap      = {}
    self.sprayerPlaceableConfigMap    = {}
    self.sprayerSourceVehicleConfigMap = {}  -- IBC liquid tanks (passive sprayer sources)
    self._sprayerDistCheckTick        = 0
    self._pendingSprayerAnimations    = {}  -- saved animation states waiting to be applied
    -- [SPS 1.0.1.8] Farm liquid lanes: animal water in / milk out (SPSM_LiquidLanes.lua)
    self.registeredLiquidLaneVehicles    = {}
    self.registeredLiquidLanePlaceables  = {}
    self.activeLiquidLanePipes           = {}
    self._nextLiquidLanePipeId           = 1
    self.liquidLaneVehicleConfigMap      = {}
    self.liquidLanePlaceableConfigMap    = {}
    self._pendingLiquidLaneConnects      = {}
    self._pendingSavedLiquidLaneConnects = {}
    self._pendingSavedSprayerConnects    = {}
    SlurryDebug.log("SlurryPipeManager created")
    return self
end

-- Returns the path to the mod's save file for the current savegame, or nil.
function SlurryPipeManager.getSavePath()
    if g_currentMission == nil then return nil end
    if g_currentMission.missionInfo == nil then return nil end
    if g_currentMission.missionInfo.savegameDirectory == nil then return nil end
    return g_currentMission.missionInfo.savegameDirectory .. "/FS25_SlurryPipeSystem.xml"
end


function SlurryPipeManager:delete()
    -- Destroy all active pipe visuals
    for _, pipeData in pairs(self.activePipes) do
        if g_spsPipeVisual ~= nil and pipeData.inst ~= nil then
            g_spsPipeVisual:destroyPipe(pipeData.inst)
        end
    end
    for _, chain in ipairs(self.pipeChains) do
        chain:delete()
    end
    self.pipeChains           = {}
    self._chainsByNetId       = {}
    self._dumpedConnections   = {}
    self.chainTerminusEntries = {}
    self.registeredVehicles    = {}
    -- [SPS 1.0.0.9.15] Crust foliage clones are world-parented and no longer
    -- die with the map's placeables — delete them explicitly on mission end.
    if SPSCrustVegetation ~= nil and SPSCrustVegetation.deleteForPlaceable ~= nil then
        -- [SPS 1.0.0.9.31] Plant instances moved from pEntry.crustInstances onto the
        -- STORE entry, so the old pEntry-level guard would now never fire and the
        -- clones would survive mission end. deleteForPlaceable is idempotent and does
        -- its own has-anything check across every store, so call it unconditionally.
        for _, entry in ipairs(self.registeredPlaceables) do
            SPSCrustVegetation.deleteForPlaceable(entry)
        end
    end
    self.registeredPlaceables  = {}
    self.sourceEntries         = {}
    self.activeFlows           = {}
    self.rubberBootPortEntries = {}
    self.pipeHolderEntries     = {}   -- [SPS 1.0.1.8] vehicle pipe holders (stow racks for the physical pipes)
    self.dsHolderEntries       = {}   -- [SPS 1.0.1.8] vehicle docking station holders (frame the carried station rides on)
    self.activePipes           = {}
    -- Sprayer cleanup
    for _, pipeData in pairs(self.activeSprayerPipes) do
        if g_spsSprayerPipeVisual ~= nil and pipeData.inst ~= nil then
            g_spsSprayerPipeVisual:destroyPipe(pipeData.inst)
        end
    end
    self.registeredSprayerVehicles   = {}
    self.registeredSprayerPlaceables = {}
    self.activeSprayerFlows          = {}
    self.activeSprayerPipes          = {}
    -- [SPS 1.0.1.8] Farm liquid lanes cleanup
    if self._llDeleteAll ~= nil then self:_llDeleteAll() end
    SlurryDebug.log("SlurryPipeManager deleted")
end

-- ---------------------------------------------------------------------------
-- Config loading
-- ---------------------------------------------------------------------------
function SlurryPipeManager:loadVehicleConfigs(modDirectory)
    SlurryPipeManager.log("loadVehicleConfigs: enter modDir=%s", tostring(modDirectory))
    self.modDirectory = modDirectory
    local configRoot   = modDirectory .. "configs/"
    local manifestPath = modDirectory .. "configs/spsConfigManifest.xml"
    local xmlFile = XMLFile.load("spsManifest", manifestPath)
    if xmlFile == nil then
        SlurryDebug.log("loadVehicleConfigs - could not load manifest: " .. manifestPath)
        return
    end
    local idx = 0
    while true do
        local key = string.format("spsConfigManifest.vehicleConfigs.vehicle(%d)", idx)
        if not xmlFile:hasProperty(key) then break end

        local matchPath = xmlFile:getString(key .. "#path")
        if matchPath ~= nil and matchPath ~= "" then
            -- Bundled fillPoints.xml location:
            --   default: derived from matchPath by stripping the trailing XML filename
            --   override: optional configFolder attribute on the manifest entry
            -- The override is needed when a modder ships multiple XMLs in a shared
            -- folder (e.g. mods/X/xml/A.xml and mods/X/xml/B.xml) — auto-derivation
            -- would collide on the same fillPoints folder, so each entry must
            -- explicitly declare its own bundled location.
            local cfgDir = xmlFile:getString(key .. "#configFolder")
            if cfgDir == nil or cfgDir == "" then
                cfgDir = matchPath:match("^(.*)/[^/]+%.xml$")
            end
            if cfgDir == nil then
                SlurryDebug.log("loadVehicleConfigs: malformed path '" .. matchPath .. "'")
            else
                local xmlFilePath = configRoot .. cfgDir .. "/fillPoints.xml"
                if fileExists(xmlFilePath) then
                    self.vehicleConfigMap[matchPath:lower()] = {
                        xmlFilePath = xmlFilePath,
                        matchPath   = matchPath,
                    }
                    SlurryDebug.log("loadVehicleConfigs: registered '" .. matchPath .. "' -> " .. xmlFilePath)
                else
                    SlurryDebug.log("loadVehicleConfigs: no fillPoints.xml at " .. xmlFilePath .. " (manifest path '" .. matchPath .. "')")
                end
            end
        end
        idx = idx + 1
    end
    xmlFile:delete()
    local vcCount = 0
    for _ in pairs(self.vehicleConfigMap) do vcCount = vcCount + 1 end
    SlurryDebug.log("SlurryPipeManager: loaded " .. tostring(vcCount) .. " vehicle configs")
end

function SlurryPipeManager:loadPlaceableConfigs(modDirectory)
    SlurryPipeManager.log("loadPlaceableConfigs: enter modDir=%s", tostring(modDirectory))
    local configRoot   = modDirectory .. "configs/"
    local manifestPath = modDirectory .. "configs/spsConfigManifest.xml"
    local xmlFile = XMLFile.load("spsManifest", manifestPath)
    if xmlFile == nil then
        SlurryDebug.log("loadPlaceableConfigs - could not load manifest: " .. manifestPath)
        return
    end
    local idx = 0
    while true do
        local key = string.format("spsConfigManifest.placeableConfigs.placeable(%d)", idx)
        if not xmlFile:hasProperty(key) then break end

        local matchPath = xmlFile:getString(key .. "#path")
        if matchPath ~= nil and matchPath ~= "" then
            -- See loadVehicleConfigs for the configFolder override rationale.
            local cfgDir = xmlFile:getString(key .. "#configFolder")
            if cfgDir == nil or cfgDir == "" then
                cfgDir = matchPath:match("^(.*)/[^/]+%.xml$")
            end
            if cfgDir == nil then
                SlurryDebug.log("loadPlaceableConfigs: malformed path '" .. matchPath .. "'")
            else
                local xmlFilePath = configRoot .. cfgDir .. "/fillPoints.xml"
                if fileExists(xmlFilePath) then
                    self.placeableConfigMap[matchPath:lower()] = {
                        xmlFilePath = xmlFilePath,
                        matchPath   = matchPath,
                    }
                    SlurryDebug.log("loadPlaceableConfigs: registered '" .. matchPath .. "' -> " .. xmlFilePath)
                else
                    SlurryDebug.log("loadPlaceableConfigs: no fillPoints.xml at " .. xmlFilePath .. " (manifest path '" .. matchPath .. "')")
                end
            end
        end
        idx = idx + 1
    end
    xmlFile:delete()
    local pcCount = 0
    for _ in pairs(self.placeableConfigMap) do pcCount = pcCount + 1 end
    SlurryDebug.log("loadPlaceableConfigs: loaded " .. tostring(pcCount) .. " placeable configs")
end

-- ---------------------------------------------------------------------------
-- Pipe colour config
-- ---------------------------------------------------------------------------
function SlurryPipeManager:loadPipeColors(modDirectory)
    SlurryPipeManager.log("loadPipeColors: enter")
    local path = modDirectory .. "configs/spsColors.xml"
    local xmlFile = XMLFile.load("spsColors", path)
    if xmlFile == nil then
        return
    end
    self.pipeColors = {}
    local idx = 0
    while true do
        local key = string.format("spsColors.color(%d)", idx)
        if not xmlFile:hasProperty(key) then break end
        table.insert(self.pipeColors, {
            name = xmlFile:getString(key .. "#name", "Color " .. (idx + 1)),
            r    = xmlFile:getFloat(key .. "#r", 0),
            g    = xmlFile:getFloat(key .. "#g", 0),
            b    = xmlFile:getFloat(key .. "#b", 0),
        })
        idx = idx + 1
    end
    xmlFile:delete()
    if #self.pipeColors > 0 then
        local c = self.pipeColors[1]
        self.currentPipeColor = { r = c.r, g = c.g, b = c.b }
        self.currentPipeColorIndex = 1
    end
    for i, c in ipairs(self.pipeColors) do
    end
    -- [SPS 1.0.0.9.30] Palette is loaded — apply the player's own saved
    -- HUD/colour preferences (per-user file, all machines incl. MP clients).
    self:loadUserSettings()
end

function SlurryPipeManager:setCurrentPipeColor(index)
    if self.pipeColors == nil or #self.pipeColors == 0 then
        return
    end
    index = math.clamp(index, 1, #self.pipeColors)
    local c = self.pipeColors[index]
    self.currentPipeColorIndex = index
    self.currentPipeColor      = { r = c.r, g = c.g, b = c.b }
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.0.9.30] Per-user settings (HUD + pipe colour picker)
-- These are per-PLAYER preferences, so they persist in the local user profile
-- (getUserProfileAppPath(), same writable root vanilla uses for storeItems.csv
-- in FSBaseMission:consoleCommandExportStoreItems) instead of the savegame.
-- Every machine — host, dedicated client, listen guest — keeps its own file.
-- The legacy savegame keys are still written/read for back-compat; the user
-- file, when present, wins (loadUserSettings is re-run after the savegame
-- values are applied in loadCouplingConnections).
-- ---------------------------------------------------------------------------
function SlurryPipeManager.getUserSettingsPath()
    if getUserProfileAppPath == nil then return nil end
    return getUserProfileAppPath() .. "FS25_SlurryPipeSystem_user.xml"
end

function SlurryPipeManager:saveUserSettings()
    local path = SlurryPipeManager.getUserSettingsPath()
    if path == nil then return end
    local xmlFile = XMLFile.create("spsUserSettings", path, "spsUserSettings")
    if xmlFile == nil then return end
    local hs = self.hudSettings or {}
    xmlFile:setInt  ("spsUserSettings#colorIndex", self.currentPipeColorIndex or 1)
    xmlFile:setBool ("spsUserSettings#hudEnabled", hs.enabled ~= false)
    xmlFile:setBool ("spsUserSettings#hudImage",   hs.image   ~= false)
    xmlFile:setBool ("spsUserSettings#hudFill",    hs.fill    ~= false)
    xmlFile:setBool ("spsUserSettings#hudCrust",   hs.crust   ~= false)
    xmlFile:setBool ("spsUserSettings#hudThick",   hs.thick   ~= false)
    xmlFile:setBool ("spsUserSettings#hudRisk",    hs.risk    ~= false)
    xmlFile:setBool ("spsUserSettings#hudPump",    hs.pump    ~= false)
    xmlFile:setFloat("spsUserSettings#hudScale",   hs.scale or 1.0)
    xmlFile:setBool ("spsUserSettings#hudHideWithHelp", hs.hideWithHelp == true)
    if hs.posX ~= nil then xmlFile:setFloat("spsUserSettings#hudPosX", hs.posX) end
    if hs.posY ~= nil then xmlFile:setFloat("spsUserSettings#hudPosY", hs.posY) end
    xmlFile:save()
    xmlFile:delete()
end

function SlurryPipeManager:loadUserSettings()
    local path = SlurryPipeManager.getUserSettingsPath()
    if path == nil then return end
    local xmlFile = XMLFile.loadIfExists("spsUserSettings", path, nil)
    if xmlFile == nil then return end
    self.hudSettings = self.hudSettings or {}
    local hs = self.hudSettings
    hs.enabled = xmlFile:getBool("spsUserSettings#hudEnabled", hs.enabled ~= false)
    hs.image   = xmlFile:getBool("spsUserSettings#hudImage",   hs.image   ~= false)
    hs.fill    = xmlFile:getBool("spsUserSettings#hudFill",    hs.fill    ~= false)
    hs.crust   = xmlFile:getBool("spsUserSettings#hudCrust",   hs.crust   ~= false)
    hs.thick   = xmlFile:getBool("spsUserSettings#hudThick",   hs.thick   ~= false)
    hs.risk    = xmlFile:getBool("spsUserSettings#hudRisk",    hs.risk    ~= false)
    hs.pump    = xmlFile:getBool("spsUserSettings#hudPump",    hs.pump    ~= false)
    hs.scale   = xmlFile:getFloat("spsUserSettings#hudScale",  hs.scale or 1.0)
    hs.hideWithHelp = xmlFile:getBool("spsUserSettings#hudHideWithHelp", hs.hideWithHelp == true)
    if xmlFile:hasProperty("spsUserSettings#hudPosX") then hs.posX = xmlFile:getFloat("spsUserSettings#hudPosX", 0.5) end
    if xmlFile:hasProperty("spsUserSettings#hudPosY") then hs.posY = xmlFile:getFloat("spsUserSettings#hudPosY", 0.985) end
    local colorIndex = xmlFile:getInt("spsUserSettings#colorIndex")
    xmlFile:delete()
    if colorIndex ~= nil then
        self:setCurrentPipeColor(colorIndex)
    end
    self._userSettingsLoaded = true
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.0.9.30] Gameplay settings (server-authoritative, MP-synced)
-- applyGameplaySettings sets the fields locally; when broadcast=true on the
-- server it also pushes the full set to every client via SPSSettingsSyncEvent.
-- requestGameplaySettings is the single entry point the settings menu uses:
-- the server applies + broadcasts; a client applies optimistically and sends
-- the request to the server (which rebroadcasts to the other clients).
-- ---------------------------------------------------------------------------
function SlurryPipeManager:applyGameplaySettings(t, broadcast)
    if t == nil then return end
    if t.realismEnabled ~= nil then self.realismEnabled = t.realismEnabled == true end
    self.featureToggles = self.featureToggles or {}
    if t.thicknessFlow ~= nil then self.featureToggles.thicknessFlow = t.thicknessFlow ~= false end
    if t.blockages ~= nil then self.featureToggles.blockages = t.blockages ~= false end
    if t.lengthFalloff ~= nil then self.featureToggles.lengthFalloff = t.lengthFalloff ~= false end
    if t.chemRatio ~= nil then self.featureToggles.chemRatio = tonumber(t.chemRatio) or 9 end   -- [SPS CHEM 2026-11-05]
    if t.chemRinses ~= nil then self.featureToggles.chemRinses = math.clamp(tonumber(t.chemRinses) or 3, 1, 3) end   -- [SPS CHEM 2026-11-06]
    if t.washoutValveManual ~= nil then self.featureToggles.washoutValveManual = t.washoutValveManual == true end   -- [SPS CHEM 2026-11-07]
    if t.chemMixing ~= nil or t.chemRatio ~= nil then
        if t.chemMixing ~= nil then self.featureToggles.chemMixing = t.chemMixing == true end   -- [SPS CHEM] default OFF
        if self.applyChemMixingSetting ~= nil then self:applyChemMixingSetting() end
    end
    if t.shearBoltEnabled ~= nil then self.shearBoltEnabled = t.shearBoltEnabled ~= false end
    if t.ibcPersistWhenEmpty ~= nil then
        self.ibcPersistWhenEmpty = t.ibcPersistWhenEmpty == true
        self:applyIbcPersistSetting()
    end
    if t.tubPersistWhenEmpty ~= nil then   -- [SPS 1.0.2.1] hand tubs
        self.tubPersistWhenEmpty = t.tubPersistWhenEmpty == true
        if self.applyTubPersistSetting ~= nil then self:applyTubPersistSetting() end
    end
    if t.physicalPipesEnabled ~= nil then
        local newOn = t.physicalPipesEnabled == true
        local wasOn = self.physicalPipesEnabled == true
        self.physicalPipesEnabled = newOn
        self.pipeModeChosen = true
        -- ORIGINAL -> PHYSICAL: the two systems never coexist, so every original pipe in this game
        -- goes now (server only; every peer gets the usual disconnect / chain-removal events).
        if newOn and not wasOn and g_server ~= nil then
            self:removeAllOriginalPipes()
        end
        -- PHYSICAL -> ORIGINAL (William 2026-10-20): the twin - every physical pipe is removed and the phys side
        -- stops (its prompts and flow paths all key on the pipes / physicalPipesEnabled).
        if wasOn and not newOn and g_server ~= nil and self.removeAllPhysicalPipes ~= nil then
            self:removeAllPhysicalPipes()
        end
        self:applyPhysicalPipesSetting()
    end
    -- [SPS 1.0.2.0] Pipe dirt on/off + speed
    if t.hoseDirtEnabled ~= nil then
        local wasOn = self.hoseDirtEnabled ~= false
        self.hoseDirtEnabled = t.hoseDirtEnabled ~= false
        if wasOn and not self.hoseDirtEnabled and g_server ~= nil then self:cleanAllHoses() end
    end
    if t.hoseDirtSpeed ~= nil then
        self.hoseDirtSpeed = math.clamp(tonumber(t.hoseDirtSpeed) or 1.0, 0.1, 5.0)
    end
    -- [SPS 1.0.2.0] Pipe leakage on/off (switching it off closes nothing: an open valve on a free end simply stops
    -- counting as connected, so the flow resolver finds no sink and the leak ends)
    if t.spillEnabled ~= nil then self.spillEnabled = t.spillEnabled == true end
    if broadcast == true and g_server ~= nil and SPSSettingsSyncEvent ~= nil then
        local ft = self.featureToggles
        -- [SPS 1.0.2.0] chemMixing was missing from this broadcast, so every settings change reset it to OFF on
        -- the clients; it is passed now, with the two dirt values and the leakage switch.
        g_server:broadcastEvent(SPSSettingsSyncEvent.new(
            self.realismEnabled, ft.thicknessFlow, ft.blockages, ft.lengthFalloff,
            self.shearBoltEnabled, self.ibcPersistWhenEmpty, self.physicalPipesEnabled, ft.chemMixing,
            self.hoseDirtEnabled, self.hoseDirtSpeed, self.spillEnabled, ft.chemRatio, ft.chemRinses, ft.washoutValveManual, self.tubPersistWhenEmpty), false, nil, nil)
    end
end

-- [SPS 1.0.2.0] Server: wipe the dirt off every physical pipe (run once when "Pipe dirt" is switched off, so the
-- pipes do not stay dirty for ever with no way to build or wash it). Washable:setDirtAmount syncs to the clients.
function SlurryPipeManager:cleanAllHoses()
    local vs = g_currentMission ~= nil and g_currentMission.vehicleSystem or nil
    local list = vs ~= nil and vs.vehicles or nil
    if list == nil then return end
    local n = 0
    for _, v in ipairs(list) do
        if v ~= nil and v.spsGetUsageLevel ~= nil and v.setDirtAmount ~= nil then
            v:setDirtAmount(0)
            n = n + 1
        end
    end
    SlurryPipeManager.log("cleanAllHoses: %d pipe(s) cleaned (pipe dirt switched off)", n)
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.1.8] Pipe mode. Shop items of the bought physical pipes (relative to the mod folder).
-- Every original-system prompt asks isOriginalPipesAllowed() first; the shop filter reads
-- storeItem.showInStore (ShopController.lua:91/564/594/630, StoreManager.lua:405), so flipping
-- that flag hides / shows the pipes on the next shop open without a restart.
-- ---------------------------------------------------------------------------
SlurryPipeManager.PHYSICAL_PIPE_STORE_ITEMS = {
    "vehicles/hoses/spsPipe.xml",   -- [SPS 1.0.1.8] every pipe in one item (Type / Length / Ends selectors)
    "vehicles/hoses/spsBowserPipe.xml",   -- [SPS 2026-11-09] the 550 Water/Chem Bowser's three pipes (one selector)
    -- [SPS 1.0.1.8] the carriable SPS Docking Station is physical-mode only (William 2026-10-21: in original mode
    -- a station is placed at a pipe end with R, never bought) - hidden with the pipes, removed with them on the switch
    "vehicles/dockingStation/dockingStation.xml",
    -- [SPS 1.0.2.1] water cages go on the end of a bought pipe and nowhere else (William 2026-12-07: "hide the water
    -- cage like we hide the pipes when in orig mode")
    "vehicles/hoses/spsCage.xml",
}

function SlurryPipeManager:isPhysicalPipesMode()
    return self.physicalPipesEnabled == true
end

function SlurryPipeManager:isOriginalPipesAllowed()
    return self.physicalPipesEnabled ~= true
end


-- [SPS 2026-11-09] <pipeHolders> parser, shared by the slurry (registerVehicle) and liquid-lane (550 bowser) roots.
-- listKey = the full key of the <pipeHolders> element. Body unchanged from the registerVehicle block it came from.
function SlurryPipeManager:readPipeHolders(xmlFile, listKey, vehicle, entry, findLinkedNode)
    entry.pipeHolderEntries = entry.pipeHolderEntries or {}
    local phIndex = 0
    while true do
        local phKey = string.format(listKey .. ".pipeHolder(%d)", phIndex)
        if not xmlFile:hasProperty(phKey) then break end
        local phName = xmlFile:getString(phKey .. "#nodeName")
        -- [SPS 1.0.1.8] config gate (README 01 §13): a holder on a carrier the buyer did not take does not exist
        local phGated = not self:configGatePasses(vehicle, xmlFile, phKey)
        local phNode = (not phGated) and findLinkedNode(phName) or nil
        if phGated then
            spsInfo(string.format("[SPS] pipeHolder id=%d '%s' not in this configuration of %s - skipped",
                xmlFile:getInt(phKey .. "#id", phIndex + 1), tostring(phName), tostring(vehicle.configFileName)))
            entry.gatedHolderNodes = entry.gatedHolderNodes or {}
            table.insert(entry.gatedHolderNodes, findLinkedNode(phName))
        elseif phNode ~= nil then
            local ph = {
                id      = xmlFile:getInt(phKey .. "#id", phIndex + 1),
                node    = phNode,
                vehicle = vehicle,
                radius  = xmlFile:getFloat(phKey .. "#radius", 1.0),
                slots   = {},
            }
            local pIndex = 0
            while true do
                local pKey = string.format(phKey .. ".placement(%d)", pIndex)
                if not xmlFile:hasProperty(pKey) then break end
                local pName = xmlFile:getString(pKey .. "#node")
                local pNode = SlurryPipeManager._physFindChildByName(phNode, pName)
                if pNode ~= nil then
                    local slot = SlurryPipeManager._physMakeSlot(pName, pNode, xmlFile:getString(pKey .. "#pipes"))
                    -- [SPS MKS8 2026-11-10] TUBE slot (tube="true"): the pipe lives inside a tube, only its START end shows
                    -- at the mouth (p01); the length rule is off (surplus bodies stack on the last point), a grab takes the
                    -- mouth body only and the pipe slides out body by body as the player walks back (SPSHoseItem). stowedShow /
                    -- stowedHide = node names shown / hidden while a pipe is in the slot (the tube's fitted / loose caps).
                    slot.tube = xmlFile:getBool(pKey .. "#tube", false)
                    -- [SPS 1.0.2.2 IC] hangerAnimation = the vehicle animation that swings this slot's hangers out
                    -- (Kotte FRC 65 SPS, SPSM_PhysPipes "PIPE HANGER ROWS")
                    slot.hangerAnim = xmlFile:getString(pKey .. "#hangerAnimation")
                    slot.position = xmlFile:getInt(pKey .. "#position")   -- [SPS 1.0.2.3] 2026-12-26 which place on the rail this slot uses, when the name's number does not say (FRC 65)
                    for attr, field in pairs({ stowedShow = "showNodes", stowedHide = "hideNodes" }) do
                        local names = xmlFile:getString(pKey .. "#" .. attr)
                        if names ~= nil and names ~= "" then
                            slot[field] = {}
                            for n in names:gmatch("%S+") do
                                local node = findLinkedNode(n)
                                if node ~= nil then
                                    table.insert(slot[field], node)
                                else
                                    print(string.format("[SPS] WARNING: pipeHolder id=%d placement '%s' %s node '%s' not found on %s",
                                        ph.id, tostring(pName), attr, tostring(n), tostring(vehicle.configFileName)))
                                end
                            end
                        end
                    end
                    if SlurryPipeManager.physApplySlotVisuals ~= nil then SlurryPipeManager.physApplySlotVisuals(slot, false) end
                    table.insert(ph.slots, slot)
                else
                    print(string.format("[SPS] WARNING: pipeHolder id=%d placement '%s' is not a child of '%s' on %s - skipped",
                        ph.id, tostring(pName), tostring(phName), tostring(vehicle.configFileName)))
                end
                pIndex = pIndex + 1
            end
            if #ph.slots == 0 then
                for i = 0, getNumOfChildren(phNode) - 1 do
                    local c = getChildAt(phNode, i)
                    local lower = string.lower(getName(c) or "")
                    if string.find(lower, "^slurry") or string.find(lower, "^water") or string.find(lower, "^milk") then
                        table.insert(ph.slots, SlurryPipeManager._physMakeSlot(getName(c), c, nil))
                    end
                end
            end
            for i = #ph.slots, 1, -1 do
                if #ph.slots[i].points < 2 and ph.slots[i].family ~= "cage" then
                    print(string.format("[SPS] WARNING: pipeHolder id=%d slot '%s' on %s has %d point(s) - needs p01..pNN from the GE placement script, skipped",
                        ph.id, tostring(ph.slots[i].name), tostring(vehicle.configFileName), #ph.slots[i].points))
                    table.remove(ph.slots, i)
                end
            end
            local names = {}
            for _, sl in ipairs(ph.slots) do names[#names + 1] = string.format("%s(%s,%d pts,%.2f m)", sl.name, sl.family, #sl.points, sl.length or 0) end
            spsInfo(string.format("[SPS] pipeHolder id=%d '%s' on %s: %d slot(s) %s", ph.id, tostring(phName),
                tostring(vehicle.configFileName), #ph.slots, table.concat(names, " ")))
            table.insert(entry.pipeHolderEntries, ph)
            table.insert(self.pipeHolderEntries, ph)
        else
            print(string.format("[SPS] WARNING: pipeHolder id=%d nodeName '%s' not found for %s - holder skipped",
                phIndex + 1, tostring(phName), tostring(vehicle.configFileName)))
        end
        phIndex = phIndex + 1
    end

    -- [SPS 2026-11-11] <cageHolder id nodeName radius cages/> (William: a holder that takes a water cage). Sits in the same
    -- <pipeHolders> list: nodeName = the node the cage hangs on (its +Z is the cage's axis, the mount end at the node), cages =
    -- the hose keys it takes (CAGE_SMALL / CAGE_LARGE / both). It is a pipe holder with ONE slot whose single point is the node
    -- itself, so the hands' stow prompt, the MP stow event, the savegame restore and "grab = take off" all work as for pipes.
    local chIndex = 0
    while true do
        local chKey = string.format(listKey .. ".cageHolder(%d)", chIndex)
        if not xmlFile:hasProperty(chKey) then break end
        local chName = xmlFile:getString(chKey .. "#nodeName")
        local cages = xmlFile:getString(chKey .. "#cages") or "CAGE_SMALL CAGE_LARGE"
        local chId = xmlFile:getInt(chKey .. "#id", 100 + chIndex + 1)
        if not self:configGatePasses(vehicle, xmlFile, chKey) then
            entry.gatedHolderNodes = entry.gatedHolderNodes or {}
            table.insert(entry.gatedHolderNodes, findLinkedNode(chName))
        else
            local chNode = findLinkedNode(chName)
            if chNode ~= nil then
                local slot = SlurryPipeManager._physMakeSlot(chName, chNode, cages)
                if slot.family ~= "cage" then
                    print(string.format("[SPS] WARNING: cageHolder id=%d '%s' on %s: cages=\"%s\" names no CAGE_* key - skipped",
                        chId, tostring(chName), tostring(vehicle.configFileName), tostring(cages)))
                else
                    -- offset="x y z" (metres, in the node's own axes): moves the hung cage clear of the tanker's collision so the
                    -- hands' ray reaches it (a cage that sits INSIDE the hull cannot be grabbed)
                    local ox, oy, oz = 0, 0, 0
                    local offStr = xmlFile:getString(chKey .. "#offset")
                    if offStr ~= nil then
                        local a, b, c = string.match(offStr, "^%s*(%-?[%d%.]+)%s+(%-?[%d%.]+)%s+(%-?[%d%.]+)")
                        if a ~= nil then ox, oy, oz = tonumber(a), tonumber(b), tonumber(c) end
                    end
                    slot.cageOffset = { ox, oy, oz }
                    local ph = { id = chId, node = chNode, vehicle = vehicle, radius = xmlFile:getFloat(chKey .. "#radius", 1.2), slots = { slot } }
                    -- requiresAnimation = a vehicle animation (door / flap) that must be open (time >= requiredAnimationTime, default 0.95)
                    local reqAnim = xmlFile:getString(chKey .. "#requiresAnimation")
                    if reqAnim ~= nil and reqAnim ~= "" then
                        ph.requiresAnim = { name = reqAnim, minTime = xmlFile:getFloat(chKey .. "#requiredAnimationTime", 0.95) }
                    end
                    spsInfo(string.format("[SPS] cageHolder id=%d '%s' on %s takes %s", chId, tostring(chName), tostring(vehicle.configFileName), cages))
                    table.insert(entry.pipeHolderEntries, ph)
                    table.insert(self.pipeHolderEntries, ph)
                end
            else
                print(string.format("[SPS] WARNING: cageHolder id=%d nodeName '%s' not found for %s - holder skipped",
                    chId, tostring(chName), tostring(vehicle.configFileName)))
            end
        end
        chIndex = chIndex + 1
    end
end

function SlurryPipeManager:applyPhysicalPipesSetting()
    local show = self.physicalPipesEnabled == true
    -- [SPS 1.0.1.8] <physicalModeHide> parts follow the mode on every registered vehicle / placeable
    if self.applyAllPhysModeHides ~= nil then self:applyAllPhysModeHides() end
    if g_storeManager == nil or self.modDirectory == nil then return end
    local n = 0
    for _, rel in ipairs(SlurryPipeManager.PHYSICAL_PIPE_STORE_ITEMS) do
        local item = g_storeManager:getItemByXMLFilename(self.modDirectory .. rel)
        if item ~= nil then
            item.showInStore = show
            n = n + 1
        end
    end
    local line = string.format("[SPS] pipe mode: %s (%d physical pipe shop item(s) %s)",
        show and "PHYSICAL pipes - original lay/connect prompts OFF" or "ORIGINAL system - physical pipes hidden in the shop",
        n, show and "shown" or "hidden")
    if self._pipeModeLine ~= line then   -- [SPS 2026-11-09] applySettings re-applies every tick of the menu: say it once
        self._pipeModeLine = line
        print(line)
    end
end

-- Counts for the warning dialogs: laid chains, connected coupling ends (vehicle + store side),
-- connected sprayer couplings, connected water/milk lane couplings.
function SlurryPipeManager:countOriginalPipes()
    local chains = #(self.pipeChains or {})
    local coupl, spr, lane = 0, 0, 0
    for _, e in ipairs(self.registeredVehicles or {}) do
        for _, c in ipairs(e.couplingEntries or {}) do if c.isConnected then coupl = coupl + 1 end end
    end
    for _, e in ipairs(self.registeredPlaceables or {}) do
        for _, c in ipairs(e.storeCouplings or {}) do if c.isConnected then coupl = coupl + 1 end end
    end
    for _, e in ipairs(self.registeredSprayerVehicles or {}) do
        for _, c in ipairs(e.couplings or {}) do if c.isConnected then spr = spr + 1 end end
    end
    for _, e in ipairs(self.registeredLiquidLaneVehicles or {}) do
        for _, c in ipairs(e.couplings or {}) do if c.isConnected then lane = lane + 1 end end
    end
    return chains, coupl, spr, lane
end

-- SERVER ONLY. Tears down every ORIGINAL-system pipe in the game - laid chains, coupler
-- connections (vehicle and store side), sprayer pipes, water/milk lanes - through the same
-- entry points the sell / unregister paths use, so every client receives the matching
-- SPSChainStateEvent / SlurryPipeDisconnectEvent / SPSSprayerDisconnectEvent /
-- SPSLiquidLaneDisconnectEvent and tears its own copy down. Called from applyGameplaySettings
-- when the mode goes ORIGINAL -> PHYSICAL.
function SlurryPipeManager:removeAllOriginalPipes()
    if g_server == nil then return 0, 0, 0, 0 end
    local nChain, nCoupl, nSpr, nLane = 0, 0, 0, 0
    -- 1. chains (they hang off couplings, so before the couplings)
    local chains = {}
    for _, c in ipairs(self.pipeChains or {}) do chains[#chains + 1] = c end
    for _, chain in ipairs(chains) do
        local netId = chain.netId
        for i, c in ipairs(self.pipeChains) do
            if c == chain then table.remove(self.pipeChains, i) break end
        end
        if chain.anchorCoupling ~= nil and chain.anchorCoupling.pipeChain == chain then
            chain.anchorCoupling.pipeChain = nil
        end
        chain:delete()
        self:commitChainRemoval(netId)   -- nil-safe; clears _chainsByNetId and broadcasts
        nChain = nChain + 1
    end
    -- 2. coupler connections: vehicle side (both ends of a vehicle<->store or vehicle<->vehicle pipe)
    for _, e in ipairs(self.registeredVehicles or {}) do
        for _, c in ipairs(e.couplingEntries or {}) do
            if c.isConnected then
                self:_forceDisconnect(e.vehicle, c)
                nCoupl = nCoupl + 1
            end
        end
    end
    -- 3. anything still connected on the store side (store<->store pipes)
    for _, e in ipairs(self.registeredPlaceables or {}) do
        for _, sc in ipairs(e.storeCouplings or {}) do
            if sc.isConnected then
                self:applyDisconnect(nil, sc.id, sc)
                if SlurryPipeDisconnectEvent ~= nil then
                    SlurryPipeDisconnectEvent.sendEvent(nil, sc.id, nil, sc)   -- placeable-owner keyed
                end
                nCoupl = nCoupl + 1
            end
        end
    end
    -- 4. sprayer pipes (vehicle side first, then any store-side leftovers)
    for _, list in ipairs({ self.registeredSprayerVehicles or {}, self.registeredSprayerPlaceables or {} }) do
        for _, e in ipairs(list) do
            for _, c in ipairs(e.couplings or {}) do
                if c.isConnected then
                    self:onSprayerCouplerDisconnect(e.object, c)
                    nSpr = nSpr + 1
                end
            end
        end
    end
    -- 5. water / milk lanes
    for _, list in ipairs({ self.registeredLiquidLaneVehicles or {}, self.registeredLiquidLanePlaceables or {} }) do
        for _, e in ipairs(list) do
            for _, c in ipairs(e.couplings or {}) do
                if c.isConnected then
                    self:onLiquidLaneDisconnect(e.object, c)
                    nLane = nLane + 1
                end
            end
        end
    end
    if self.doseRemoveOrigLinks ~= nil then nLane = nLane + self:doseRemoveOrigLinks() end   -- [SPS 1.0.2.1] bowser IBC hoses
    print(string.format("[SPS] pipe mode: switched to PHYSICAL - removed %d chain(s), %d coupler connection end(s), %d sprayer pipe(s), %d water/milk pipe(s) of the original system",
        nChain, nCoupl, nSpr, nLane))
    return nChain, nCoupl, nSpr, nLane
end

-- [SPS 1.0.2.0] spsPipeDirt <0..1> - sets the dirt of EVERY physical pipe at once (server / host only; Washable syncs it to
-- the clients). Test aid for the "Pipe dirt" settings: dirt builds in REAL time (90 real min at full rate, Normal game
-- dirt setting halves it, plugged-but-idle quarters it), so waiting for it in a test is hopeless. No arg = report.
function SlurryPipeManager:consolePipeDirt(arg)
    local vs = g_currentMission ~= nil and g_currentMission.vehicleSystem or nil
    local list = vs ~= nil and vs.vehicles or nil
    if list == nil then return "spsPipeDirt: no vehicle list" end
    local amount = tonumber(arg)
    local n, sum = 0, 0
    for _, v in ipairs(list) do
        if v ~= nil and v.spsGetUsageLevel ~= nil and v.getDirtAmount ~= nil then
            if amount ~= nil and g_server ~= nil and v.setDirtAmount ~= nil then
                v:setDirtAmount(math.clamp(amount, 0, 1))
            end
            n = n + 1
            sum = sum + (v:getDirtAmount() or 0)
        end
    end
    if amount ~= nil and g_server == nil then return "spsPipeDirt: server / host only" end
    return string.format("spsPipeDirt: %d pipe(s), average dirt %.2f%s | setting: dirt %s, speed %.2fx (use: spsPipeDirt 0..1)",
        n, n > 0 and sum / n or 0, amount ~= nil and string.format(" (set to %.2f)", math.clamp(amount, 0, 1)) or "",
        self.hoseDirtEnabled ~= false and "on" or "OFF", self.hoseDirtSpeed or 1)
end

function SlurryPipeManager:consolePhysicalPipes(arg)
    if arg == nil or arg == "" then
        return string.format("spsPhysicalPipes: %s (use: spsPhysicalPipes on|off)", self.physicalPipesEnabled and "on" or "off")
    end
    local on = (string.lower(arg) == "on" or arg == "1" or string.lower(arg) == "true")
    self:requestGameplaySettings({ physicalPipesEnabled = on })
    return "spsPhysicalPipes: " .. (self.physicalPipesEnabled and "on" or "off")
end

function SlurryPipeManager:requestGameplaySettings(t)
    if t == nil then return end
    if g_server ~= nil then
        self:applyGameplaySettings(t, true)
    else
        -- Client: apply optimistically, then ask the server to apply +
        -- rebroadcast to the other clients (this sender is excluded there).
        self:applyGameplaySettings(t, false)
        if SPSSettingsSyncEvent ~= nil and SPSSettingsSyncEvent.sendRequest ~= nil then
            SPSSettingsSyncEvent.sendRequest()
        end
    end
end

-- Single gate for every realism feature. Returns false whenever the master is off.
-- For an optional sub-feature (key given) it additionally requires that toggle to be
-- on (default on). With no key it just reports the master — used by the mandatory
-- features (store thickening, crust) that ride the master directly.
function SlurryPipeManager:isFeatureEnabled(key)
    if not self.realismEnabled then return false end
    if key == nil then return true end
    return self.featureToggles[key] ~= false
end

-- ---------------------------------------------------------------------------
-- [SPS CRUST v1.0.0.10.2] Shared game clock
--
-- Every time-based crust process (store crusting, mobile agitator, fixed PTO
-- agitator) reads game hours from ONE source: Giants' own monotonic clock,
-- Environment:getMonotonicHour() = currentMonotonicDay * 24 + dayTime / 3600000.
--
-- Why not dt: converting a real-millisecond dt into game time needs the live
-- timescale, and the previous code used Environment.timeAdjustment for that.
-- timeAdjustment is NOT a timescale -- Environment.lua sets it as
-- 1 / daysPerPeriod, a season-length normaliser -- so every crust process was
-- running at 1/daysPerPeriod of REAL time and ignoring the player's timescale
-- entirely. Reading the monotonic hour instead is timescale-correct by
-- construction (Environment advances dayTime by dt * getEffectiveTimeScale())
-- and is jump-safe: sleeping, fast-forward and save/load simply produce a
-- larger delta rather than silently losing time.
-- ---------------------------------------------------------------------------

-- Absolute game hour, or nil while the environment is not yet available.
function SlurryPipeManager:getGameHour()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    if env == nil or env.getMonotonicHour == nil then return nil end
    local ok, h = pcall(env.getMonotonicHour, env)
    if not ok or type(h) ~= "number" then return nil end
    return h
end

-- Game hours elapsed since this owner last consumed the clock.
--
-- owner is any table with a life at least as long as the process (a vehicle
-- entry, a fixedAgitator table, the manager itself); field is the key the
-- last-read stamp is parked under, so one owner can drive several independent
-- processes. Returns 0 on the first call (nothing to charge yet) and 0 on any
-- backwards step, so a clock rewind can never produce negative mixing.
--
-- IMPORTANT: an intermittent process (an agitator that stops and restarts) MUST
-- call releaseGameHours when it goes inactive. Otherwise the whole idle period
-- lands on its first active tick as one enormous delta.
function SlurryPipeManager:consumeGameHours(owner, field)
    if owner == nil then return 0 end
    local now = self:getGameHour()
    if now == nil then return 0 end
    local last = owner[field]
    owner[field] = now
    if last == nil then return 0 end
    local d = now - last
    if d <= 0 then return 0 end
    return d
end

-- Drop an owner's stamp so the next consumeGameHours starts fresh at 0.
function SlurryPipeManager:releaseGameHours(owner, field)
    if owner ~= nil then owner[field] = nil end
end

-- Clamp an XML-supplied crust multiplier into the sane band. nil -> 1.0.
function SlurryPipeManager.clampCrustMult(v)
    if type(v) ~= "number" then return 1.0 end
    return math.max(SlurryPipeManager.CRUST_MULT_MIN,
           math.min(SlurryPipeManager.CRUST_MULT_MAX, v))
end

function SlurryPipeManager:findVehicleConfigForVehicle(vehicle)
    SlurryPipeManager.log("findVehicleConfigForVehicle: %s", tostring(vehicle and vehicle.configFileName))
    if vehicle.configFileName == nil then return nil end

    -- Embedded config check: does the vehicle's own XML carry a <slurryPipeSystem>
    -- element? If so, the vehicle is self-contained and overrides any internal
    -- manifest match. This is what lets third-party modders ship SPS-ready
    -- vehicles that include their own couplers, animations, and node references
    -- without ever touching the SPS mod folder.
    -- Do NOT query vehicle.xmlFile here. By onFinishedLoading its underlying C
    -- handle can already be released while the Lua wrapper is still non-nil
    -- (XMLFile:delete does not nil the table), so vehicle.xmlFile:hasProperty()
    -- throws "Unknown entity id ... for 'object' in method 'hasXMLProperty'".
    -- Load a fresh handle we own from the vehicle's own config file (guaranteed
    -- valid), query it, delete it. nil schema is fine: hasProperty forwards
    -- straight to hasXMLProperty and needs no schema.
    local embeddedXml = XMLFile.loadIfExists("spsEmbeddedSlurryCheck", vehicle.configFileName, nil)
    if embeddedXml ~= nil then
        local isEmbedded = embeddedXml:hasProperty("vehicle.slurryPipeSystem")
        embeddedXml:delete()
        if isEmbedded then
            SlurryDebug.log("findVehicleConfigForVehicle: embedded <slurryPipeSystem> found in " .. tostring(vehicle.configFileName))
            return {
                xmlFilePath  = vehicle.configFileName,    -- used for nodeTree path resolution
                xmlKeyPrefix = "vehicle.",                -- prepended to every "slurryPipeSystem..." read
                isEmbedded   = true,
            }
        end
    end

    -- Path-tail match against manifest entries. configFileName is the full path
    -- Giants gives us (e.g. "C:/.../mods/FS25_Pichon_BMIX80/BMIX.xml" or
    -- "data/vehicles/kaweco/profi2/profi2.xml"). A manifest entry with
    -- path="data/vehicles/kaweco/profi2/profi2.xml" matches when the vehicle's
    -- configFileName ENDS with that exact path (case-insensitive). Forward-
    -- slash-only — Giants always reports forward slashes in paths.
    local cfn = SPSConfigPath.matchPath(vehicle.configFileName)   -- [1.0.2.3] a replaced XML (MoreRealistic) matches on its original
    for matchPathLower, config in pairs(self.vehicleConfigMap) do
        if cfn:sub(-#matchPathLower) == matchPathLower then
            SlurryDebug.log("findVehicleConfigForVehicle: matched '" .. config.matchPath .. "'")
            return config
        end
    end
    SlurryDebug.log("findVehicleConfigForVehicle: no match for '" .. vehicle.configFileName .. "'")
    return nil
end


-- ---------------------------------------------------------------------------
-- [SPS PERF 1.0.0.9.1] Cached front for findVehicleConfigForVehicle.
-- The finder is a pure function of vehicle.configFileName (manifest + embedded
-- XML checks are fixed for the whole session), yet it is invoked from per-frame
-- and per-tick paths (FillTrigger/LoadTrigger hooks in init.lua, the discharge
-- gates in ManureBarrelOverride) — and every call loaded + parsed the vehicle's
-- XML from disk via XMLFile.loadIfExists. On dedicated servers with vehicles in
-- fill triggers this stalled the main thread every tick (reported as ~45 km/h
-- speed caps + steering lag). Results are now cached per configFileName;
-- `false` marks a cached negative. Never invalidated: the config set is static
-- after load. Purely additive — the original function above is untouched and
-- still does the real work on first sight of each configFileName.
-- ---------------------------------------------------------------------------
SlurryPipeManager._findVehicleConfigUncached = SlurryPipeManager.findVehicleConfigForVehicle
function SlurryPipeManager:findVehicleConfigForVehicle(vehicle)
    -- [SPS 1.0.1.4] Mission/contract vehicles are never SPS-captured — same
    -- guard as findSprayerVehicleConfigForVehicle, for the same reason: SPS
    -- blocks every vanilla fill path on a captured vehicle, and a leased
    -- contract tanker that cannot be filled cannot complete its contract.
    -- Instance check, deliberately ABOVE the configFileName cache: a leased and
    -- an owned copy of the same tanker share a configFileName but must answer
    -- differently. Store tagging passes a bare shim table with no
    -- propertyState, so it is unaffected.
    if vehicle ~= nil and VehiclePropertyState ~= nil
       and vehicle.propertyState == VehiclePropertyState.MISSION then
        return nil
    end
    if vehicle == nil or vehicle.configFileName == nil then
        return SlurryPipeManager._findVehicleConfigUncached(self, vehicle)
    end
    local cache = self._vehicleCfgCache
    if cache == nil then
        cache = {}
        self._vehicleCfgCache = cache
    end
    local hit = cache[vehicle.configFileName]
    if hit ~= nil then
        if hit == false then return nil end
        return hit
    end
    local config = SlurryPipeManager._findVehicleConfigUncached(self, vehicle)
    if config == nil then
        cache[vehicle.configFileName] = false
    else
        cache[vehicle.configFileName] = config
    end
    return config
end

function SlurryPipeManager:findPlaceableConfigForPlaceable(placeable)
    SlurryPipeManager.log("findPlaceableConfigForPlaceable: %s", tostring(placeable and placeable.configFileName))
    if placeable.configFileName == nil then return nil end

    -- Embedded config check: does the placeable's own XML carry a
    -- <slurryPipeSystem> element? See findVehicleConfigForVehicle for rationale.
    -- See findVehicleConfigForVehicle for rationale: placeable.xmlFile's handle can
    -- be dead by the time we run while the Lua wrapper is still non-nil, which crashes
    -- hasProperty. Load a fresh owned handle from the placeable's config file instead.
    local embeddedXml = XMLFile.loadIfExists("spsEmbeddedPlaceableSlurryCheck", placeable.configFileName, nil)
    if embeddedXml ~= nil then
        local isEmbedded = embeddedXml:hasProperty("placeable.slurryPipeSystem")
        embeddedXml:delete()
        if isEmbedded then
            SlurryDebug.log("findPlaceableConfigForPlaceable: embedded <slurryPipeSystem> found in " .. tostring(placeable.configFileName))
            return {
                xmlFilePath  = placeable.configFileName,
                xmlKeyPrefix = "placeable.",
                isEmbedded   = true,
            }
        end
    end

    -- Path-tail match against manifest entries. Same rule as vehicles.
    local cfn = placeable.configFileName:lower():gsub("\\", "/")
    for matchPathLower, config in pairs(self.placeableConfigMap) do
        if cfn:sub(-#matchPathLower) == matchPathLower then
            SlurryDebug.log("findPlaceableConfigForPlaceable: matched '" .. config.matchPath .. "'")
            return config
        end
    end
    SlurryDebug.log("findPlaceableConfigForPlaceable: no match for '" .. placeable.configFileName .. "'")
    return nil
end

-- ---------------------------------------------------------------------------
-- readEffectParams  [SPS 1.0.0.10.5]
-- Reads the per-config <effects> timing/shaping attributes that were previously
-- hardcoded in the effect builders. Time attributes are authored in SECONDS
-- (matching every other time attribute in SPS and the shipped configs, e.g.
-- startDelay="0.1" on a smoke node = the 100 ms the code used to hardcode);
-- converted to engine milliseconds here.
--
-- Every default reproduces the previous hardcoded value exactly, so a config
-- that declares nothing behaves byte-for-byte as before.
--
-- effectClass, materialType and positionUpdateNodes remain unread: the effect
-- objects are built directly rather than through the effect manager's schema,
-- so the class and the smoke node are structural, not selectable.
--
-- Smoke is optional — the smoke sub-table is always returned (defaults apply)
-- but is only consumed when a smoke node actually resolved.
-- ---------------------------------------------------------------------------
function SlurryPipeManager.readEffectParams(xmlFile, effectsKey)
    local function secs(key, defaultSeconds)
        local v = xmlFile:getFloat(key, nil)
        if type(v) ~= "number" or v < 0 then v = defaultSeconds end
        return v * 1000
    end
    local sKey = effectsKey .. ".effectNode(0)"   -- stream (PipeEffect)
    local mKey = effectsKey .. ".effectNode(1)"   -- smoke  (ShaderPlaneEffect)

    local ep = {}
    ep.stream = {
        maxBending    = xmlFile:getFloat(sKey .. "#maxBending",    0.8),
        extraDistance = xmlFile:getFloat(sKey .. "#extraDistance", 0.1),
        fadeInTime    = secs(sKey .. "#fadeInTime",    1.0),
        fadeOutTime   = secs(sKey .. "#fadeOutTime",   1.0),
        planeFadeTime = secs(sKey .. "#planeFadeTime", 1.0),
        startDelay    = secs(sKey .. "#startDelay",    0.0),
        stopDelay     = secs(sKey .. "#stopDelay",     0.0),
    }
    ep.smoke = {
        fadeInTime    = secs(mKey .. "#fadeInTime",    1.0),
        fadeOutTime   = secs(mKey .. "#fadeOutTime",   1.0),
        planeFadeTime = secs(mKey .. "#planeFadeTime", 1.0),
        startDelay    = secs(mKey .. "#startDelay",    0.1),
        stopDelay     = secs(mKey .. "#stopDelay",     0.1),
        alignToWorldY = xmlFile:getBool(mKey .. "#alignToWorldY", true),
    }
    return ep
end

-- Fallback set used when a build site has no <effects> block to read from
-- (the legacy single effect resolved by node name, or a nodeTree config).
-- Values are the previous hardcoded values, already in milliseconds.
function SlurryPipeManager.defaultEffectParams()
    return {
        stream = {
            maxBending = 0.8, extraDistance = 0.1,
            fadeInTime = 1000, fadeOutTime = 1000, planeFadeTime = 1000,
            startDelay = 0, stopDelay = 0,
        },
        smoke = {
            fadeInTime = 1000, fadeOutTime = 1000, planeFadeTime = 1000,
            startDelay = 100, stopDelay = 100,
            alignToWorldY = true,
        },
    }
end

-- ---------------------------------------------------------------------------
-- registerVehicle
-- ---------------------------------------------------------------------------
function SlurryPipeManager:registerVehicle(vehicle)
    SlurryPipeManager.log("registerVehicle: enter %s", tostring(vehicle and vehicle.configFileName))
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then return end
    end

    local config = self:findVehicleConfigForVehicle(vehicle)
    if config == nil then
        SlurryDebug.log("registerVehicle - no config for " .. tostring(vehicle.configFileName))
        return
    end

    -- Embedded configs use the vehicle's own xmlFile (already loaded by Giants);
    -- bundled configs open the SPS-internal fillPoints.xml. Track which one so
    -- we know whether to call delete() at the end (we MUST NOT delete the
    -- vehicle's own xmlFile — Giants owns it).
    local xmlFile
    local xmlFileOwned = false
    if config.isEmbedded then
        xmlFile = vehicle.xmlFile
    else
        xmlFile = XMLFile.load("spsVehiclePoints", config.xmlFilePath)
        xmlFileOwned = true
    end
    if xmlFile == nil then
        SlurryDebug.log("registerVehicle - XML load failed: " .. tostring(config.xmlFilePath))
        return
    end

    local kp = config.xmlKeyPrefix or ""

    -- [SPS 1.0.0.9.24] Per-config coupler animation definitions: an optional
    -- <couplerAnimations> block inside THIS config's xml (same format as
    -- configs/couplerAnimations.xml). nil when absent. Passed into every
    -- bind() below so third-party configs can define their own animations
    -- without editing SPS files; local ids shadow global ids for this
    -- config's couplings only.
    local localAnimLibrary = nil
    if SPSCouplerAnimator ~= nil and SPSCouplerAnimator.parseLocal ~= nil then
        localAnimLibrary = SPSCouplerAnimator.parseLocal(xmlFile, kp .. "slurryPipeSystem.")
    end

    local entry = {
        vehicle               = vehicle,
        config                = config,
        linkedNodes           = {},
        armEntries            = {},
        couplingEntries       = {},
        blockageEntries       = {},
        blockageRollTimer     = 0,
        receiverEntries       = {},
        rubberBootPortEntries = {},
        pipeHolderEntries     = {},
        dsHolderEntries       = {},
        pumpControlEntries    = {},
        litersPerSecond       = xmlFile:getFloat(kp .. "slurryPipeSystem.flow#litersPerSecond", SlurryPipeManager.DEFAULT_LITERS_PER_SECOND),
        -- Separate fill (suck-in) and empty (push-out / spread) rates, litres/second.
        -- Resolution order (set just below): SPS fill/empty -> SPS single litersPerSecond
        -- -> vanilla in the same file (fillTriggerVehicle / dischargeNode) -> default.
        fillLitersPerSecond   = nil,
        emptyLitersPerSecond  = nil,
        pressure              = {
            maxPressure     = xmlFile:getFloat(kp .. "slurryPipeSystem.pressure#maxPressure",     SlurryPipeManager.DEFAULT_MAX_PRESSURE),
            minThreshold    = xmlFile:getFloat(kp .. "slurryPipeSystem.pressure#minThreshold",    SlurryPipeManager.DEFAULT_MIN_THRESHOLD),
            minBuildTime    = xmlFile:getFloat(kp .. "slurryPipeSystem.pressure#minBuildTime",    SlurryPipeManager.DEFAULT_MIN_BUILD_TIME),
            maxBuildTime    = xmlFile:getFloat(kp .. "slurryPipeSystem.pressure#maxBuildTime",    SlurryPipeManager.DEFAULT_MAX_BUILD_TIME),
            fallTimeWorking = xmlFile:getFloat(kp .. "slurryPipeSystem.pressure#fallTimeWorking", SlurryPipeManager.DEFAULT_FALL_TIME_WORKING),
            fallTimeEmpty   = xmlFile:getFloat(kp .. "slurryPipeSystem.pressure#fallTimeEmpty",   SlurryPipeManager.DEFAULT_FALL_TIME_EMPTY),
            purgeTime       = xmlFile:getFloat(kp .. "slurryPipeSystem.pressure#purgeTime",       SlurryPipeManager.DEFAULT_PURGE_TIME),
            gravityFlowScalar = xmlFile:getFloat(kp .. "slurryPipeSystem.pressure#gravityFlowScalar", SlurryPipeManager.DEFAULT_GRAVITY_FLOW_SCALAR),
            openTop         = xmlFile:getBool(kp  .. "slurryPipeSystem.pressure#openTop", false),
            -- [SPS 1.0.2.0] an open lid / top fill (spec_cover state > 0) vents the tank to atmosphere within HOLE_VENT_TIME;
            -- coverVents="false" opts a vehicle out (a cover that is not a tank lid).
            coverVents      = xmlFile:getBool(kp  .. "slurryPipeSystem.pressure#coverVents", true),
        },
        selfPowered           = xmlFile:getBool(kp .. "slurryPipeSystem.pump#selfPowered", false),
        conduit               = xmlFile:getBool(kp .. "slurryPipeSystem.pump#conduit", false),
        -- [SPS 1.0.1.6] Optional changeover-lever animation, named in the
        -- vehicle XML's own <animations>. Convention: animation time 0 = FILL
        -- (lever on vacuum), time 1 = DISCHARGE (lever on pressure). Played on
        -- every direction toggle and snapped to the right pose on register /
        -- savegame restore (see updateDirectionAnimation, SPSM_Flow).
        directionAnimationName = xmlFile:getString(kp .. "slurryPipeSystem.pump#directionAnimation"),
        -- [SPS 1.0.2.0] directionAnimationCentreOff="true": three-position lever - time 0 = FILL, 0.5 = CENTRE
        -- (pump off), 1 = DISCHARGE. The lever sits centred while the pump is off and swings to the set
        -- direction when the pump starts (Kotte TSA).
        directionAnimationCentreOff = xmlFile:getBool(kp .. "slurryPipeSystem.pump#directionAnimationCentreOff", false),
        -- allowCoverInPressure="true": when the directionAnimation is also the tanker's fold animation, SPS normally applies
        -- the <foldingParts toggleCover...> limits to the lever pose (top fill only in vacuum, closed on the switch to
        -- pressure - installCoverGate, SPSM_Flow). true = the fold limits never block the cover: it opens in either mode.
        allowCoverInPressure = xmlFile:getBool(kp .. "slurryPipeSystem.pump#allowCoverInPressure", false),
        -- [SPS 1.0.2.0] Rear/cab valve animations (Kotte TSA), vehicle <animations> names, time 0 =
        -- closed, 1 = open. valveAnimation = the control lever; valveOpenAnimations = valves that open
        -- in BOTH directions; valveFillAnimations / valveEmptyAnimations = extra valves per direction.
        -- Shared valves go through the demand counter (SPSM_Flow spsAnimDemand).
        valveAnimationName       = xmlFile:getString(kp .. "slurryPipeSystem.pump#valveAnimation"),
        -- spring-return lever: one-shot animations (0 -> swing -> back to 0) played FORWARD on open / on close,
        -- never reversed (Kotte TSA hydrControl lever)
        valveOpenPulseAnimationName  = xmlFile:getString(kp .. "slurryPipeSystem.pump#valveOpenPulseAnimation"),
        valveClosePulseAnimationName = xmlFile:getString(kp .. "slurryPipeSystem.pump#valveClosePulseAnimation"),
        valveOpenAnimationNames  = SlurryPipeManager.splitAnimationNames(xmlFile:getString(kp .. "slurryPipeSystem.pump#valveOpenAnimations")),
        valveFillAnimationNames  = SlurryPipeManager.splitAnimationNames(xmlFile:getString(kp .. "slurryPipeSystem.pump#valveFillAnimations")),
        valveEmptyAnimationNames = SlurryPipeManager.splitAnimationNames(xmlFile:getString(kp .. "slurryPipeSystem.pump#valveEmptyAnimations")),
        pumpType              = nil,   -- resolved just below from pump#pumpType
        agitatorOnly          = xmlFile:getBool(kp .. "slurryPipeSystem#agitatorOnly", false),
        -- [SPS 1.0.1.4] Optional explicit vehicle-role declaration on the slurry
        -- block root: <slurryPipeSystem vehicleRole="slurry"> forces the vehicle to
        -- never be fert-exempt; vehicleRole="fertiliser" forces the exemption.
        -- Absent (default) -> the registration path decides (see
        -- SlurryPipeManager:isFertExemptVehicle in SPSM_Pressure.lua).
        vehicleRole           = xmlFile:getString(kp .. "slurryPipeSystem#vehicleRole", nil),
        -- Per-vehicle shear-bolt opt-in. Only vehicles whose fillPoints carry
        -- <shearBolt bolt="true"/> get a PTO shear bolt (wear, snap, freeze, and the
        -- walk-up repair activatable). Default false: no bolt, no wear, no activatable.
        shearBolt             = xmlFile:getBool(kp .. "slurryPipeSystem.shearBolt#bolt", false),
        -- [SPS 1.0.1.5] Front-mount pass-through declaration. When enabled, this
        -- vehicle's SPS endpoints never use its own (capacity-0) fill unit — the
        -- tank side of every session is the "receiver": the vehicle its Giants
        -- connection hoses are attached to. hoseSpecTypes lists the hose
        -- specType values that constitute the slurry circuit (space-separated,
        -- config-driven so no pack names live in Lua). Resolution + runtime
        -- state live in SPSM_FrontMount.lua; frontMount stays nil when the
        -- block is absent or disabled so non-front-mount vehicles pay nothing.
        frontMount            = nil,   -- resolved just below from frontMount#enabled
        nodeTreeRoot          = nil,
        sourceEntry           = nil,
        xmlFileOwned          = xmlFileOwned,
        state = {
            pumpRunning       = false,
            valveOpen         = false,
            direction         = SPS_DIRECTION_FILL,
            spreaderValveOpen = false,
            pressure          = 0,      -- signed bar, -maxPressure .. +maxPressure
            purging           = false,  -- true while venting to 0 after an opposing flip (set in Phase 2)
            thickness         = 0,      -- 0..1 slurry thickness (DM gauge) CARRIED by the tanker (inherited on fill, reset on empty)
            crust             = 0,      -- 0..1 un-mixed/lumpiness CARRIED by the tanker (inherited from the store's crust on fill; drives blockages; reset on empty)
        },
    }

    -- ---------------------------------------------------------------------
    -- Resolve the tanker drive model (pumpType). One explicit attribute per
    -- config, four values:
    --   "vacuum"  : stored-pressure model (build/hold/taper, ±bar gauge)
    --   "HVP"     : high-volume pump — pump-gated (PTO on = flow, off = stop),
    --               l/s gauge, spread rate falls with slurry thickness
    --   "conduit" : pump station — pump-gated, drives the conduit transfer HUD
    --   "openTop" : passive vessel (FRC) — never builds/holds pressure, no gauge
    -- Legacy fallbacks keep older configs working: an existing pump#conduit="true"
    -- maps to "conduit", an existing pressure#openTop="true" maps to "openTop".
    -- A missing attribute defaults to "vacuum" with a one-time warning so a modder
    -- who forgot to tag a third-party tanker can see it in the log.
    local rawPumpType = xmlFile:getString(kp .. "slurryPipeSystem.pump#pumpType", nil)
    local resolvedPumpType
    if rawPumpType ~= nil then
        resolvedPumpType = tostring(rawPumpType)
    elseif entry.conduit == true then
        resolvedPumpType = "conduit"
    elseif entry.pressure ~= nil and entry.pressure.openTop == true then
        resolvedPumpType = "openTop"
    else
        resolvedPumpType = "vacuum"
    end
    -- Normalise / validate.
    if resolvedPumpType ~= "vacuum" and resolvedPumpType ~= "HVP"
       and resolvedPumpType ~= "conduit" and resolvedPumpType ~= "openTop" then
        resolvedPumpType = "vacuum"
    end
    entry.pumpType = resolvedPumpType
    -- Derive the legacy flags from pumpType so existing call sites (conduit HUD,
    -- the openTop pressure exemption) keep working with no further change.
    entry.conduit = (resolvedPumpType == "conduit")
    if resolvedPumpType == "openTop" and entry.pressure ~= nil then
        entry.pressure.openTop = true
    end

    -- ---------------------------------------------------------------------
    -- [SPS 1.0.1.8] Resolve the front-mount pass-through declaration.
    -- <frontMount enabled="true" hoseSpecTypes="a b" hoseTypes="c d"/>
    --   * hoseSpecTypes — specType values of the slurry circuit on tractors
    --     whose pairing uses specTypes (xerion: saddleTracSlurryTanker/...Semi).
    --     Matched ONLY against a hose's specType.
    --   * hoseTypes — plain hose type values for NORMAL tractors' side
    --     carriers (e.g. TOOL_CONNECTOR_TOP_RIGHT). Matched ONLY against
    --     hoses that have NO specType, mirroring vanilla: plain hoses plug
    --     plain carrier targets, specType'd hoses need specType'd targets.
    -- Enabled with both lists empty is a config error: no hose could ever
    -- qualify, so warn and treat as disabled.
    -- ---------------------------------------------------------------------
    -- [SPS 1.0.2.0] <attachedCouplers enabled="true"/>: an IMPLEMENT (dribble bar) whose pipe couplers are extra couplers
    -- of the tanker it is hitched to. The implement keeps its own coupling entries (nodes, ids, handle, clamp animations,
    -- pipe plugs), but its flow runs on the TANKER's pump, direction, pressure and tank, and the tanker's controls drive it.
    entry.attachedCouplers = xmlFile:getBool(kp .. "slurryPipeSystem.attachedCouplers#enabled", false)

    -- [SPS 1.0.2.0] Separate VACUUM limits (William 2026-11-05, Major tanker: +1.5 bar pressure, -0.94 bar vacuum). Every
    -- one is optional and falls back to its pressure twin, so a config that sets none behaves exactly as before:
    --   maxVacuum (magnitude, bar)  minThresholdVacuum  minBuildTimeVacuum / maxBuildTimeVacuum
    --   fallTimeWorkingVacuum / fallTimeEmptyVacuum
    if entry.pressure ~= nil then
        local pc, pk = entry.pressure, kp .. "slurryPipeSystem.pressure#"
        pc.maxVacuum             = xmlFile:getFloat(pk .. "maxVacuum",             pc.maxPressure)
        pc.minThresholdVacuum    = xmlFile:getFloat(pk .. "minThresholdVacuum",    pc.minThreshold)
        pc.minBuildTimeVacuum    = xmlFile:getFloat(pk .. "minBuildTimeVacuum",    pc.minBuildTime)
        pc.maxBuildTimeVacuum    = xmlFile:getFloat(pk .. "maxBuildTimeVacuum",    pc.maxBuildTime)
        pc.fallTimeWorkingVacuum = xmlFile:getFloat(pk .. "fallTimeWorkingVacuum", pc.fallTimeWorking)
        pc.fallTimeEmptyVacuum   = xmlFile:getFloat(pk .. "fallTimeEmptyVacuum",   pc.fallTimeEmpty)
    end

    if xmlFile:getBool(kp .. "slurryPipeSystem.frontMount#enabled", false) == true then
        local function parseSet(raw)
            local set, n = {}, 0
            for token in string.gmatch(raw or "", "%S+") do
                set[token] = true
                n = n + 1
            end
            return set, n
        end
        local specTypeSet, nSpec = parseSet(xmlFile:getString(kp .. "slurryPipeSystem.frontMount#hoseSpecTypes", ""))
        local typeSet,     nType = parseSet(xmlFile:getString(kp .. "slurryPipeSystem.frontMount#hoseTypes", ""))
        -- [SPS 1.0.2.0] receiver="attacher": the tank is simply the vehicle this one is hitched to (a dribble bar / injector
        -- behind a tanker, no tractor hose bridge between them), so no hose lists are needed. keepSpreaderValve="true": the
        -- unit is ALSO a spreader, so it keeps its spreader-valve key (a pure pass-through front mount loses it).
        local recvAttacher = xmlFile:getString(kp .. "slurryPipeSystem.frontMount#receiver", "") == "attacher"
        local keepSpreaderValve = xmlFile:getBool(kp .. "slurryPipeSystem.frontMount#keepSpreaderValve", false)
        if nSpec + nType == 0 and not recvAttacher then
            print(string.format(
                "[SPS] WARNING: frontMount enabled with no hoseSpecTypes and no hoseTypes in '%s' — front mount disabled",
                tostring(config.xmlFilePath)))
        else
            entry.frontMount = {
                hoseSpecTypes         = specTypeSet,
                hoseTypes             = typeSet,
                receiverAttacher      = recvAttacher,
                keepSpreaderValve     = keepSpreaderValve,
                receiver              = nil,   -- cached by updateFrontMounts
                receiverReason        = nil,
                receiverFillUnitIndex = nil,
            }
        end
    end

    -- ---------------------------------------------------------------------
    -- Resolve fill (suck-in) and empty (push-out / spread) rates, litres/second.
    -- The SPS section always wins; vanilla is only a same-file fallback.
    --   1. SPS  slurryPipeSystem.flow#fillLitersPerSecond / #emptyLitersPerSecond
    --   2. SPS  slurryPipeSystem.flow#litersPerSecond  (single, used for both)
    --   3. Vanilla in the SAME file: fillTriggerVehicle#litersPerSecond (fill) and
    --      the first dischargeNode#emptySpeed (empty). Only reachable for an embedded
    --      <slurryPipeSystem> in a vehicle's own XML — a separate fillPoints.xml does
    --      not contain the vanilla nodes, so those configs must set the SPS rates.
    --   4. Default (DEFAULT_LITERS_PER_SECOND).
    local spsFill  = xmlFile:getFloat(kp .. "slurryPipeSystem.flow#fillLitersPerSecond",  nil)
    local spsEmpty = xmlFile:getFloat(kp .. "slurryPipeSystem.flow#emptyLitersPerSecond", nil)
    local spsBoth  = xmlFile:getFloat(kp .. "slurryPipeSystem.flow#litersPerSecond",      nil)
    local vanFill  = xmlFile:getFloat(kp .. "fillTriggerVehicle#litersPerSecond",         nil)
    local vanEmpty = xmlFile:getFloat(kp .. "dischargeable.dischargeNode(0)#emptySpeed",  nil)

    entry.fillLitersPerSecond  = spsFill  or spsBoth or vanFill  or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
    entry.emptyLitersPerSecond = spsEmpty or spsBoth or vanEmpty or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
    -- Keep the single-value field as the empty rate so any legacy reader stays sane.
    entry.litersPerSecond      = entry.emptyLitersPerSecond
    -- [SPS 1.0.2.0] optional: this vehicle's gravity leak onto the ground in L/s (default LEAK_TANKER_LPS, SPSM_Flow)
    entry.leakLitersPerSecond  = xmlFile:getFloat(kp .. "slurryPipeSystem.flow#leakLitersPerSecond", nil)

    -- Load nodeTree
    local nodeTreePath = xmlFile:getString(kp .. "slurryPipeSystem.nodeTree#filename")
    if nodeTreePath ~= nil then
        local configFolder = config.xmlFilePath:match("^(.*[/\\])")
        local fullPath     = configFolder .. nodeTreePath
        local nodeTreeRoot = loadI3DFile(fullPath)
        if nodeTreeRoot ~= nil and nodeTreeRoot ~= 0 then
            entry.nodeTreeRoot = nodeTreeRoot
            local function findByName(root, name)
                if getName(root) == name then return root end
                for i = 0, getNumOfChildren(root) - 1 do
                    local found = findByName(getChildAt(root, i), name)
                    if found ~= nil then return found end
                end
                return nil
            end
            -- Store effect nodes BEFORE linking (they will be moved out of nodeTreeRoot)
            entry.effectNode = findByName(nodeTreeRoot, "effect")
            entry.smokeNode  = findByName(nodeTreeRoot, "pipeEffectSmoke")
            local c0 = getChildAt(nodeTreeRoot, 0)
            if c0 ~= nil and c0 ~= 0 then
                for gi = 0, getNumOfChildren(c0) - 1 do
                    local g = getChildAt(c0, gi)
                    for ci = 0, getNumOfChildren(g) - 1 do
                        local cont = getChildAt(g, ci)
                    end
                end
            end
            local spsRoot = getChildAt(nodeTreeRoot, 0)
            if spsRoot ~= nil and spsRoot ~= 0 then
                for groupIdx = 0, getNumOfChildren(spsRoot) - 1 do
                    local group = getChildAt(spsRoot, groupIdx)
                    for containerIdx = 0, getNumOfChildren(group) - 1 do
                        local container  = getChildAt(group, containerIdx)
                        local targetName = getName(container)
                        -- [SPS 1.0.1.6] All-components search (Abbey 3000: the
                        -- container target lives on component 2, the sprung tank
                        -- body — rootNode is only component 1, see
                        -- SlurryNodeUtil.findVehicleNodeByName).
                        local liveParent = SlurryNodeUtil.findVehicleNodeByName(vehicle, targetName, false)
                        -- [SPS 1.0.1.4] Whitespace-tolerant retry. GIANTS Editor
                        -- saves node names with invisible trailing spaces; the
                        -- Abbey 3000's live "slurryPipeSystem " node failed the
                        -- exact match and every SPS node (couplers, blockage,
                        -- controls, surface refs) was silently left unlinked.
                        -- Exact match first, trimmed second, loud warning naming
                        -- the offending node so the author can fix the i3d.
                        if liveParent == nil and targetName ~= nil then
                            liveParent = SlurryNodeUtil.findVehicleNodeByName(vehicle, targetName, true)
                            if liveParent ~= nil then
                                print(string.format(
                                    "[SPS] WARNING: nodeTree container '%s' on %s only matched vehicle node '%s' after trimming whitespace — fix the node name in the i3d",
                                    tostring(targetName), tostring(vehicle.configFileName), tostring(getName(liveParent))))
                            end
                        end
                        if liveParent ~= nil then
                            local children = {}
                            for childIdx = 0, getNumOfChildren(container) - 1 do
                                table.insert(children, getChildAt(container, childIdx))
                            end
                            for _, spsNode in ipairs(children) do
                                removeFromPhysics(spsNode)
                                link(liveParent, spsNode)
                                addToPhysics(spsNode)
                                table.insert(entry.linkedNodes, spsNode)
                            end
                        else
                        end
                    end
                end
            end
            -- [SPS 1.0.1.6] One always-on line so a support log shows at a glance
            -- that the nodeTree authoring path ran and how much of it linked.
            -- Both authoring styles are supported and compose: nodeTree-linked
            -- nodes are resolved first, the vehicle's own i3d second.
            spsInfo(string.format("[SPS] nodeTree '%s': %d node(s) linked onto %s",
                tostring(nodeTreePath), #entry.linkedNodes, tostring(vehicle.configFileName)))
        else
            -- [SPS 1.0.1.6] Was SlurryDebug-gated; a declared-but-unloadable
            -- nodeTree is always an authoring/packaging bug worth one loud line.
            print(string.format("[SPS] WARNING: nodeTree '%s' declared but could not be loaded (%s) on %s",
                tostring(nodeTreePath), tostring(fullPath), tostring(vehicle.configFileName)))
        end
    end


    local function findLinkedNode(name)
        if name == nil or name == "" then return nil end
        for _, n in ipairs(entry.linkedNodes) do
            if getName(n) == name then return n end
        end
        -- Fallback: nodes authored in the vehicle's own i3d. [SPS 1.0.1.6] Searches
        -- ALL components — rootNode is only component 1, and e.g. the Abbey 3000
        -- authors its SPS nodes on component 2, the sprung tank body (see
        -- SlurryNodeUtil.findVehicleNodeByName).
        local found = SlurryNodeUtil.findVehicleNodeByName(vehicle, name, false)
        if found ~= nil then return found end
        -- [SPS 1.0.1.4] Whitespace-tolerant last resort. GIANTS Editor happily
        -- saves node names with trailing spaces ("slurryPipeSystem "), which are
        -- invisible in the editor and fail every exact comparison above — the
        -- Abbey 3000 shipped exactly this and lost ALL of its couplers silently.
        -- Only reached when the exact search failed, so clean configs never pay
        -- for it; when it rescues a node it says so loudly, naming the offender,
        -- so the author can fix the i3d.
        local want = name:match("^%s*(.-)%s*$")
        for _, n in ipairs(entry.linkedNodes) do
            local nm = getName(n)
            if nm ~= nil and nm:match("^%s*(.-)%s*$") == want then found = n break end
        end
        if found == nil then found = SlurryNodeUtil.findVehicleNodeByName(vehicle, name, true) end
        if found ~= nil then
            print(string.format(
                "[SPS] WARNING: node '%s' on %s only matched after trimming whitespace (actual name '%s') — fix the node name in the i3d",
                tostring(name), tostring(vehicle.configFileName), tostring(getName(found))))
        end
        return found
    end

    -- Surface height reference (opaque tanks have no fill volume to read a head
    -- from). Two authored nodes mark the slurry surface at empty and at full; the
    -- live world surface Y is lerp(emptyNode.y, fullNode.y, fillLevel/capacity).
    -- Resolved by name from the vehicle tree (moves with the vehicle, so it stays
    -- tilt-correct). Used by head equalisation; preferred over a fill volume when
    -- present so both sides of a coupling measure head the same way.
    do
        local emptyName = xmlFile:getString(kp .. "slurryPipeSystem.surfaceRef#emptyNode")
        local fullName  = xmlFile:getString(kp .. "slurryPipeSystem.surfaceRef#fullNode")
        if emptyName ~= nil and fullName ~= nil then
            local en = findLinkedNode(emptyName)
            local fn = findLinkedNode(fullName)
            if en ~= nil and fn ~= nil then
                entry.surfaceRef = { emptyNode = en, fullNode = fn }
                SlurryPipeManager.log("registerVehicle: surfaceRef resolved empty='%s' full='%s' on %s",
                    tostring(emptyName), tostring(fullName), tostring(vehicle.configFileName))
            else
                SlurryPipeManager.log("registerVehicle: surfaceRef names NOT found (empty='%s'->%s full='%s'->%s) on %s",
                    tostring(emptyName), tostring(en), tostring(fullName), tostring(fn), tostring(vehicle.configFileName))
            end
        end
    end

    -- Embedded i3d support: when no separate nodeTree.i3d is declared, the effect
    -- nodes ("effect" / "pipeEffectSmoke") are authored directly in the vehicle's
    -- own i3d. They were never resolved in that case (effectNode/smokeNode only get
    -- set inside the nodeTree block above), so the streaming effect was skipped.
    -- Resolve them here by name from the vehicle tree as a fallback. Names must be
    -- unique in the vehicle i3d (searchTree returns the first depth-first hit).
    if entry.effectNode == nil then
        entry.effectNode = findLinkedNode("effect")
    end
    if entry.smokeNode == nil then
        entry.smokeNode = findLinkedNode("pipeEffectSmoke")
    end
    if entry.nodeTreeRoot == nil and (entry.effectNode ~= nil or entry.smokeNode ~= nil) then
        SlurryPipeManager.logMP(string.format("[SPS] embedded pipe effect nodes resolved from vehicle i3d (effect=%s smoke=%s) for %s",
            tostring(entry.effectNode), tostring(entry.smokeNode), tostring(vehicle.configFileName)))
    end

    -- Fill arms
    -- getActiveConfigIndex resolves the active 0-based slot for any config type.
    -- Defaults to "cylindered" for vehicles that use the standard cylindered spec.
    local function getActiveConfigIndex(configType)
        local ct = configType or "cylindered"
        if vehicle.configurations ~= nil and vehicle.configurations[ct] ~= nil then
            return vehicle.configurations[ct] - 1
        end
        return nil
    end

    -- configIndexMatches: true when the 0-based activeIndex appears in a
    -- comma-separated list of indices (e.g. "1,2,3"; whitespace tolerant). Used by
    -- the fillArm primary/secondary, pipeCoupling and rubberBootPort config gates.
    local function configIndexMatches(indexStr, activeIndex)
        if indexStr == nil or activeIndex == nil then return false end
        for token in string.gmatch(indexStr, "[^,]+") do
            local n = tonumber((token:gsub("%s+", "")))
            if n ~= nil and n == activeIndex then
                return true
            end
        end
        return false
    end

    -- -----------------------------------------------------------------------
    -- [SPS 1.0.1.11] Injected Giants connection hoses (front-mount pass-through
    -- on NORMAL tractors). The config declares the hose; SPSM_FrontMount.lua
    -- builds the live hose entry inside the vehicle's own spec_connectionHoses
    -- with the exact field set vanilla ConnectionHoses:loadHoseNode produces,
    -- so all downstream vanilla code (connect, tool-connection bridging,
    -- per-frame hose updates, detach cleanup) treats it as a native hose.
    -- Config sites:
    --   * <frontMount><hose .../></frontMount>
    --     - the front mount's PLAIN-type hose for normal tractors. The Xerion
    --       pairing keeps using the vanilla specType hoses in the vehicle's
    --       own XML; on the Xerion the injected plain hose is suppressed by
    --       SPSM_FrontMount's specType-circuit check, so no duplicate hose
    --       can appear (the xerion4000 front joint also carries a plain
    --       carrier target).
    --   * <tractorMountFillArms accepted="true"> on the RECEIVER tanker:
    --       <hose .../>       - the tanker's plain-type hose. Multiple <hose>
    --         entries may be declared with an optional #cylinderedConfigIndex
    --         gate (comma-separated 0-based indices, #configType override,
    --         same convention as fillArm/pipeCoupling); the FIRST entry whose
    --         gate matches the active config (or that has no gate) is
    --         injected. Lets one config file serve config-dependent hose
    --         mount points (Samson topPipe01/topPipe02).
    --       <staticPipe .../> - a static pipe mesh shown ONLY when its
    --         #cylinderedConfigIndex gate matches the active config; hidden
    --         otherwise (Samson samsonFillPipe_PT vs samsonFillPipe_Sap2).
    --         No gate = always shown. Resolved and set once at registration:
    --         vehicle configurations are fixed per instance.
    -- Hose attributes mirror vanilla <connectionHoses><hose> where meaningful:
    --   node (NAME, resolved via findLinkedNode: SPS nodeTree first, then the
    --   vehicle's own i3d), type, length, diameter, isTwoPointHose,
    --   inputAttacherJointIndex (single index; the plural spelling
    --   inputAttacherJointIndices is accepted for a single value).
    -- Optional <objectChange node=".." visibilityActive=".." visibilityInactive=".."
    --   initialState="inactive"/> child: a static mesh switched with the
    --   hose's connection state, driven on transitions by SPSM_FrontMount's
    --   tick. initialState="inactive" additionally applies the inactive
    --   visibility ONCE at injection, for SPS-owned meshes that load visible
    --   in the nodeTree (Profi2/Samson coupler: hidden until first connect).
    --   Omit it for meshes whose load-time state is owned by the vehicle's
    --   own vanilla objectChanges (front mount hydraulicHoses).
    -- -----------------------------------------------------------------------
    if self.spsInjectConfiguredHoses ~= nil then
        local function parseInjectedHoseDef(hoseKey, context)
            if not xmlFile:hasProperty(hoseKey) then return nil end
            local nodeName = xmlFile:getString(hoseKey .. "#node", nil)
            local node     = findLinkedNode(nodeName)
            if node == nil then
                print(string.format(
                    "[SPS] WARNING: injected hose node '%s' not found on '%s' (%s) - hose skipped",
                    tostring(nodeName), tostring(vehicle.configFileName), tostring(context)))
                return nil
            end
            local jointIdx = xmlFile:getInt(hoseKey .. "#inputAttacherJointIndex", nil)
            if jointIdx == nil then
                jointIdx = xmlFile:getInt(hoseKey .. "#inputAttacherJointIndices", 1)
            end
            local def = {
                node                    = node,
                nodeName                = nodeName,
                type                    = xmlFile:getString(hoseKey .. "#type", "TOOL_CONNECTOR_TOP_RIGHT"),
                length                  = xmlFile:getFloat(hoseKey .. "#length", 2),
                diameter                = xmlFile:getFloat(hoseKey .. "#diameter", 0.18),
                isTwoPointHose          = xmlFile:getBool(hoseKey .. "#isTwoPointHose", true),
                inputAttacherJointIndex = jointIdx or 1,
                -- [SPS 1.0.1.11] straighteningFactor: vanilla hose attribute
                -- (ConnectionHoses.lua:804/883). Multiplies the hose type's
                -- base start-straightening; the curve's first control point is
                -- (0,0,-startStraightening) in the hose node's local space, so
                -- a higher factor keeps the pipe straight along the mount
                -- node's -Z for a longer stretch out of the coupler before it
                -- sags. Default 1 = vanilla behaviour.
                straighteningFactor     = xmlFile:getFloat(hoseKey .. "#straighteningFactor", 1),
            }
            local ocKey = hoseKey .. ".objectChange(0)"
            if xmlFile:hasProperty(ocKey) then
                local ocName = xmlFile:getString(ocKey .. "#node", nil)
                local ocNode = findLinkedNode(ocName)
                if ocNode ~= nil then
                    def.objectChange = {
                        node                 = ocNode,
                        visibilityActive     = xmlFile:getBool(ocKey .. "#visibilityActive", true),
                        visibilityInactive   = xmlFile:getBool(ocKey .. "#visibilityInactive", false),
                        applyInitialInactive = (xmlFile:getString(ocKey .. "#initialState", nil) == "inactive"),
                    }
                else
                    print(string.format(
                        "[SPS] WARNING: injected hose objectChange node '%s' not found on '%s' (%s) - objectChange skipped",
                        tostring(ocName), tostring(vehicle.configFileName), tostring(context)))
                end
            end
            return def
        end

        -- passesConfigGate: shared gate for <hose> and <staticPipe>. No
        -- #cylinderedConfigIndex attribute = always passes.
        local function passesConfigGate(key)
            local cfgStr = xmlFile:getString(key .. "#cylinderedConfigIndex", nil)
            if cfgStr == nil then return true end
            local cfgType = xmlFile:getString(key .. "#configType", "cylindered")
            return configIndexMatches(cfgStr, getActiveConfigIndex(cfgType))
        end

        if entry.frontMount ~= nil then
            entry.frontMount.hoseDef = parseInjectedHoseDef(
                kp .. "slurryPipeSystem.frontMount.hose(0)", "frontMount")
        end
        if xmlFile:getBool(kp .. "slurryPipeSystem.tractorMountFillArms#accepted", false) == true then
            -- Receiver hose: first config-gate match wins.
            local hi = 0
            while true do
                local hoseKey = string.format(kp .. "slurryPipeSystem.tractorMountFillArms.hose(%d)", hi)
                if not xmlFile:hasProperty(hoseKey) then break end
                if passesConfigGate(hoseKey) then
                    entry.receiverHoseDef = parseInjectedHoseDef(hoseKey, "tractorMountFillArms")
                    break
                end
                hi = hi + 1
            end
            -- Static pipes: visibility set once from the config gate.
            local pi = 0
            while true do
                local spKey = string.format(kp .. "slurryPipeSystem.tractorMountFillArms.staticPipe(%d)", pi)
                if not xmlFile:hasProperty(spKey) then break end
                local spName = xmlFile:getString(spKey .. "#node", nil)
                local spNode = findLinkedNode(spName)
                if spNode ~= nil then
                    setVisibility(spNode, passesConfigGate(spKey))
                else
                    print(string.format(
                        "[SPS] WARNING: staticPipe node '%s' not found on '%s' (tractorMountFillArms) - skipped",
                        tostring(spName), tostring(vehicle.configFileName)))
                end
                pi = pi + 1
            end
        end
        if (entry.frontMount ~= nil and entry.frontMount.hoseDef ~= nil)
           or entry.receiverHoseDef ~= nil then
            self:spsInjectConfiguredHoses(vehicle, entry)
        end
    end

    local armIndex = 0
    while true do
        local armKey = string.format(kp .. "slurryPipeSystem.fillArms.fillArm(%d)", armIndex)
        if not xmlFile:hasProperty(armKey) then break end

        local armId   = xmlFile:getInt(armKey .. "#id", armIndex + 1)
        local tipType = xmlFile:getString(armKey .. "#tipType", SPS_TIP_TYPE_OPEN_PIT)

        local cfgIndexStr = xmlFile:getString(armKey .. "#cylinderedConfigIndex")
        if cfgIndexStr ~= nil then
            local cfgType     = xmlFile:getString(armKey .. "#configType", "cylindered")
            local activeIndex = getActiveConfigIndex(cfgType)
            if activeIndex ~= nil and not configIndexMatches(cfgIndexStr, activeIndex) then
                armIndex = armIndex + 1
                continue
            end
        end

        -- Optional SECONDARY config gate. The primary gate above allows only one
        -- configType per arm; this adds a second condition so one arm can depend on
        -- a different config as well (e.g. bare PT arm only when NO suction head).
        --   #configType2  : second configuration name (e.g. "design6")
        --   #configIndex2 : 0-based active index(es), comma-separated (e.g. "1,2")
        --   #configMode2  : "require" (default) keep only when index2 matches;
        --                   "exclude" drop when index2 matches
        local cfg2Str = xmlFile:getString(armKey .. "#configIndex2")
        if cfg2Str ~= nil then
            local cfg2Type = xmlFile:getString(armKey .. "#configType2", "cylindered")
            local cfg2Mode = xmlFile:getString(armKey .. "#configMode2", "require")
            local active2  = getActiveConfigIndex(cfg2Type)
            if active2 ~= nil then
                local matches2 = configIndexMatches(cfg2Str, active2)
                if (cfg2Mode == "exclude" and matches2)
                or (cfg2Mode ~= "exclude" and not matches2) then
                    SlurryDebug.log(string.format(
                        "fillArm id=%s dropped by secondary gate (configType2=%s index2=%s mode=%s active2=%s)",
                        tostring(armId), tostring(cfg2Type), tostring(cfg2Str),
                        tostring(cfg2Mode), tostring(active2)))
                    armIndex = armIndex + 1
                    continue
                end
            end
        end

        local armEntry = {
            id                = armId,
            tipType           = tipType,
            fillUnitIndex     = xmlFile:getInt(armKey .. "#fillUnitIndex", 1),
            isConnected       = false,
            connectedSource   = nil,
            connectedBootPort = nil,
        }

        if tipType == SPS_TIP_TYPE_RUBBER_BOOT then
            local tipName = xmlFile:getString(armKey .. "#tipNodeName")
            armEntry.tipNode = findLinkedNode(tipName)
            if armEntry.tipNode == nil then
                print(string.format(
                    "[SPS] WARNING: fillArm id=%s (RUBBER_BOOT) skipped — tipNodeName '%s' not found in nodeTree for %s",
                    tostring(armEntry.id), tostring(tipName), tostring(vehicle.configFileName)))
                armIndex = armIndex + 1
                continue
            end
        elseif tipType == SPS_TIP_TYPE_OPEN_PIT then
            armEntry.centreNode = findLinkedNode(xmlFile:getString(armKey .. "#centreNodeName"))
            if armEntry.centreNode == nil then
                print(string.format(
                    "[SPS] WARNING: fillArm id=%s (OPEN_PIT) skipped — centreNodeName not found in nodeTree for %s",
                    tostring(armEntry.id), tostring(vehicle.configFileName)))
                armIndex = armIndex + 1
                continue
            end
        elseif tipType == SPS_TIP_TYPE_RUBBER_BOOT_PIT then
            local tipName = xmlFile:getString(armKey .. "#tipNodeName")
            armEntry.tipNode    = findLinkedNode(tipName)
            armEntry.centreNode = findLinkedNode(xmlFile:getString(armKey .. "#centreNodeName"))
            -- [SPS 1.0.1.6] A declared tip node that fails to resolve silently
            -- kills BOOT detection while pit detection carries on via the centre
            -- node — the arm looks alive but can never connect to a rubber boot.
            -- Field case: Saddle Trac front mount. Warn loudly, always.
            if tipName ~= nil and armEntry.tipNode == nil then
                print(string.format(
                    "[SPS] WARNING: fillArm id=%s (RUBBER_BOOT_PIT) tipNodeName '%s' not found in nodeTree for %s — boot detection DISABLED for this arm",
                    tostring(armEntry.id), tostring(tipName), tostring(vehicle.configFileName)))
            elseif tipName == nil then
                -- [SPS 1.0.1.7] Absent attribute is as fatal for boots as an
                -- unresolved one, and was silent. Field case: tip node named in
                -- centreNodeName by mistake — arm looked alive (pit detection
                -- fine) but could never connect to a rubber boot.
                print(string.format(
                    "[SPS] WARNING: fillArm id=%s (RUBBER_BOOT_PIT) has no tipNodeName attribute in %s — boot detection DISABLED for this arm",
                    tostring(armEntry.id), tostring(vehicle.configFileName)))
            end
            if armEntry.tipNode == nil and armEntry.centreNode == nil then
                print(string.format(
                    "[SPS] WARNING: fillArm id=%s (RUBBER_BOOT_PIT) skipped — neither tipNodeName nor centreNodeName resolved for %s",
                    tostring(armEntry.id), tostring(vehicle.configFileName)))
                armIndex = armIndex + 1
                continue
            end
        end

        -- Optional per-arm embedded pipe effect. Resolves an effect transform node
        -- (its child(0) is the PipeEffect shape) and a smoke node from the vehicle's
        -- own i3d by the names declared in the arm's <effects> block. Only the node
        -- names are read here; the actual PipeEffect/ShaderPlaneEffect is built later
        -- once the effect classes and materials are available. Additive: arms with no
        -- <effects> block simply have no per-arm stream.
        -- [SPS 1.0.0.10.5] Smoke is OPTIONAL: only the stream effect node is
        -- required. effectNode(1) (smoke) may be absent from the <effects> block
        -- or unresolvable; the stream still builds without it. Timing/shaping
        -- attributes are read from the block per arm (readEffectParams) rather
        -- than hardcoded — defaults reproduce the previous hardcoded values.
        local armEffectKey = armKey .. ".effects"
        if xmlFile:hasProperty(armEffectKey) then
            local eName = xmlFile:getString(armEffectKey .. ".effectNode(0)#effectNode")
            local sName = xmlFile:getString(armEffectKey .. ".effectNode(1)#effectNode")
            local eNode = findLinkedNode(eName)
            local sNode = findLinkedNode(sName)
            if eNode ~= nil then
                armEntry.effectNode   = eNode
                armEntry.smokeNode    = sNode  -- may be nil (smoke optional)
                armEntry.effectParams = SlurryPipeManager.readEffectParams(xmlFile, armEffectKey)
            end
        end

        table.insert(entry.armEntries, armEntry)
        armIndex = armIndex + 1
    end

    -- Embedded detection nodes: a node authored in the vehicle's own i3d sits inside a
    -- container named after the arm it belongs to (e.g. SPS_fillArmCentre02 under a
    -- "turretPTArm04" container). That container is a static authoring copy, so the
    -- node never moves. Relink each detection node under the LIVE arm of the same name,
    -- so it follows the real moving arm. World position is preserved so the node stays
    -- where authored. No XML/nodeTree declaration is needed; the container name drives
    -- it. Nodes whose name has no matching live arm (chassis couplers) are left alone.
    --
    -- The live-arm search must be DETERMINISTIC and IDEMPOTENT: arm names are duplicated
    -- (real arm + SPS authoring copy + effect copy), and registerVehicle re-runs on
    -- every config change. So we reject any candidate that lives under an "SPS_*" or
    -- "pipeEffects" subtree (walking its ancestors). That always resolves to the real
    -- moving arm, and re-running simply relinks the node onto the same arm it is already
    -- under (a no-op) instead of flipping it back onto a static copy.
    do
        local function isAuthoringCopy(node)
            local p = node
            while p ~= nil and p ~= 0 do
                local nm = getName(p)
                if nm == "pipeEffects" or (nm ~= nil and nm:sub(1, 4) == "SPS_") then
                    return true
                end
                p = getParent(p)
            end
            return false
        end
        local relinked = {}
        local function relinkUnderNamedArm(spsNode)
            if spsNode == nil or relinked[spsNode] or not entityExists(spsNode) then return end
            local container = getParent(spsNode)
            if container == nil then return end
            local armName = getName(container)
            local live = nil
            local function search(root)
                if live ~= nil or root == nil then return end
                if getName(root) == armName and not isAuthoringCopy(root) then
                    live = root
                    return
                end
                for i = 0, getNumOfChildren(root) - 1 do
                    search(getChildAt(root, i))
                end
            end
            -- [SPS 1.0.1.6] All components, not just rootNode (= component 1):
            -- a live arm authored on a later component was invisible here.
            if vehicle.components ~= nil and #vehicle.components > 0 then
                for _, comp in ipairs(vehicle.components) do
                    search(comp.node)
                    if live ~= nil then break end
                end
            else
                search(vehicle.rootNode)
            end
            if live ~= nil then
                -- Pose-INDEPENDENT re-seat. The authoring container is a static copy of
                -- the arm in its REST pose, so the node's LOCAL transform relative to that
                -- container already encodes the correct arm-relative offset. Capture that
                -- local transform and re-apply it under the live arm. We do NOT read the
                -- live arm's current world pose here.
                --
                -- Why this matters: Cylindered:onPostLoad restores a savegame's moved arm
                -- BEFORE Vehicle:onFinishedLoading (where this relink runs). The previous
                -- worldToLocal(live, authoredWorld) baked whatever pose the arm held at
                -- relink time, so on reload the node was seated at the rest-pose world spot
                -- relative to the moved arm (node snapped to zero while the arm sat in its
                -- saved position). Preserving the authored local transform is invariant to
                -- the live arm's pose, so fresh and reloaded sessions both seat correctly.
                local lx, ly, lz = getTranslation(spsNode)
                local rx, ry, rz = getRotation(spsNode)
                removeFromPhysics(spsNode)
                link(live, spsNode)
                addToPhysics(spsNode)
                setTranslation(spsNode, lx, ly, lz)
                setRotation(spsNode, rx, ry, rz)
                relinked[spsNode] = true
            end
        end
        for _, ae in ipairs(entry.armEntries) do
            relinkUnderNamedArm(ae.tipNode)
            relinkUnderNamedArm(ae.centreNode)
            -- Per-arm embedded pipe effect/smoke transforms are authored under
            -- pipeEffects containers named after the live arm parts. Relink them the
            -- same way so the stream tracks the arm (the PipeEffect is built off the
            -- node's child shape, so it follows once the transform is re-parented).
            relinkUnderNamedArm(ae.effectNode)
            relinkUnderNamedArm(ae.smokeNode)
        end
    end


    -- Load fill arm effects from the effect nodes (separate nodeTree.i3d OR, for an
    -- embedded config, the vehicle's own i3d — resolved above). Gate on the effect
    -- nodes existing rather than on a nodeTree file being present, so embedded
    -- configs build the same effect. The inner effectNode/smokeNode nil-check is
    -- unchanged and still guards the actual build.
    entry.pipeEffects = nil
    -- Build helper (additive): assembles one PipeEffect + ShaderPlaneEffect pair for
    -- a given effect/smoke node pair and returns the {pe, se} list. Called once for
    -- the legacy single effect (entry.effectNode/smokeNode) and once per arm that
    -- declares its own embedded <effects> nodes, so a tanker can show more than one
    -- stream (one per arm variant).
    -- [SPS 1.0.0.10.5] smokeNode is OPTIONAL (may be nil): the stream builds on
    -- its own; the ShaderPlaneEffect smoke layer is only added when a smoke node
    -- resolved. Vanilla PipeEffect:update nil-guards positionUpdateNodes, so nil
    -- is safe there. effectParams carries the per-config <effects> XML attributes
    -- (nil -> defaults identical to the previous hardcoded values).
    local function buildSpsPipeEffectSet(effectNode, smokeNode, effectParams)
        if not vehicle.isClient then return nil end
        local ep = effectParams or SlurryPipeManager.defaultEffectParams()
        if effectNode ~= nil then
            -- Register classes if needed
            if g_effectManager:getEffectClass("PipeEffect") == nil and PipeEffect ~= nil then
                g_effectManager:registerEffectClass("PipeEffect", PipeEffect)
            end
            if g_effectManager:getEffectClass("ShaderPlaneEffect") == nil and ShaderPlaneEffect ~= nil then
                g_effectManager:registerEffectClass("ShaderPlaneEffect", ShaderPlaneEffect)
            end
            -- Build effects manually — avoids needing a registered schema on our xmlFile
            local effects = {}
            -- PipeEffect on the stream node
            local pe = PipeEffect.new()
            pe.parent        = vehicle
            pe.baseDirectory = vehicle.baseDirectory
            pe.rootNodes     = effectNode
            pe.node          = getChildAt(effectNode, 0)  -- pipeEffect Shape, not the TG
            pe.maxBending    = ep.stream.maxBending
            pe.extraDistance = ep.stream.extraDistance
            pe.updateDistance = true
            pe.distance      = 0
            pe.controlPointY = 0
            pe.worldTarget   = { 0, 0, 0 }
            pe.controlPoint  = { 10, 0.25, 0, 0 }
            pe.shapeScaleSpread   = { 0.6, 1, 1, 0 }
            pe.uvScaleSpeedFreqAmp = nil
            -- nil when no smoke node: PipeEffect:update nil-guards this field
            pe.positionUpdateNodes = smokeNode ~= nil and { smokeNode } or nil
            pe.materialType  = "spsSlurryPipe"
            pe.materialTypeId = 1
            pe.dynamicFillType = false
            pe.hasValidMaterial = false
            pe.lastFillTypeIndex = nil
            pe.fadeInTime    = ep.stream.fadeInTime
            pe.fadeOutTime   = ep.stream.fadeOutTime
            pe.startDelay    = ep.stream.startDelay
            pe.stopDelay     = ep.stream.stopDelay
            pe.currentDelay  = ep.stream.startDelay
            pe.state         = ShaderPlaneEffect.STATE_OFF
            pe.planeFadeTime = ep.stream.planeFadeTime
            pe.fadeCur = { -1, 1 }
            pe.fadeDir = { 1, 1 }
            pe.fadeX   = { -1, 1 }
            pe.fadeY   = { -1, 1 }
            pe.alwaysVisibile = false
            pe.showOnFirstUse = false
            pe.prio      = 0
            pe.deleteListeners  = {}
            pe.startRestriction = {}
            pe.allowUpdate   = true
            pe.lastUpdateTime = 0
            setVisibility(pe.node, false)
            g_effectManager:setUpdateDistance({ pe }, math.huge)
            table.insert(effects, pe)
            -- Apply slurry material directly — "pipe" type has no LIQUIDMANURE entry in MaterialManager
            if g_spsSlurryMaterial ~= nil then
                setMaterial(pe.node, g_spsSlurryMaterial, 0)
                pe.hasValidMaterial = true
                pe.useBaseMaterial  = true
            end
            -- ShaderPlaneEffect on the smoke node — OPTIONAL layer, only built
            -- when a smoke node resolved. The stream works alone without it.
            if smokeNode ~= nil then
                local se = ShaderPlaneEffect.new()
                se.parent        = vehicle
                se.baseDirectory = vehicle.baseDirectory
                se.rootNodes     = smokeNode
                se.node          = smokeNode
                se.materialType  = "unloadingSmoke"
                se.materialTypeId = 1
                se.dynamicFillType = false
                se.hasValidMaterial = false
                se.lastFillTypeIndex = nil
                se.fadeInTime    = ep.smoke.fadeInTime
                se.fadeOutTime   = ep.smoke.fadeOutTime
                se.startDelay    = ep.smoke.startDelay
                se.stopDelay     = ep.smoke.stopDelay
                se.currentDelay  = ep.smoke.startDelay
                se.state         = ShaderPlaneEffect.STATE_OFF
                se.planeFadeTime = ep.smoke.planeFadeTime
                se.fadeCur = { -1, 1 }
                se.fadeDir = { 1, 1 }
                se.fadeX   = { -1, 1 }
                se.fadeY   = { -1, 1 }
                se.alignToWorldY  = ep.smoke.alignToWorldY
                se.alignXAxisToWorldY = false
                se.alwaysVisibile = false
                se.showOnFirstUse = false
                se.prio      = 0
                se.deleteListeners  = {}
                se.startRestriction = {}
                se.allowUpdate   = true
                se.lastUpdateTime = 0
                setVisibility(smokeNode, false)
                g_effectManager:setUpdateDistance({ se }, math.huge)
                table.insert(effects, se)
            end
            return effects
        end
        return nil
    end

    -- Hide every declared per-arm effect mesh once at registration, INDEPENDENT of
    -- the config gate. Embedded effect meshes live in the vehicle's own i3d and are
    -- present in every config (and in the shop), so they are visible by default until
    -- something hides them. The per-arm build below only hides the arm that is
    -- currently gated-in (and only on a client), so we sweep all fillArm <effects>
    -- blocks here (no gate, no client check) and hide the stream shape (child 0 of the
    -- effect transform, matching pe.node) plus the smoke node. The streaming code
    -- re-shows them on demand. Mirrors how the legacy single-effect build hides the
    -- base tanker's one mesh unconditionally.
    do
        local hideArmIndex = 0
        while true do
            local hKey = string.format(kp .. "slurryPipeSystem.fillArms.fillArm(%d)", hideArmIndex)
            if not xmlFile:hasProperty(hKey) then break end
            local hEffKey = hKey .. ".effects"
            if xmlFile:hasProperty(hEffKey) then
                local eNode = findLinkedNode(xmlFile:getString(hEffKey .. ".effectNode(0)#effectNode"))
                local sNode = findLinkedNode(xmlFile:getString(hEffKey .. ".effectNode(1)#effectNode"))
                if eNode ~= nil and entityExists(eNode) and getNumOfChildren(eNode) > 0 then
                    setVisibility(getChildAt(eNode, 0), false)
                end
                if sNode ~= nil and entityExists(sNode) then
                    setVisibility(sNode, false)
                end
            end
            hideArmIndex = hideArmIndex + 1
        end
    end

    -- Legacy single effect (separate nodeTree.i3d, or embedded effect/pipeEffectSmoke
    -- resolved by name above). [SPS 1.0.0.10.5] Smoke optional: only the effect
    -- node gates the build; smokeNode may be nil. No <effects> block exists for
    -- this path, so defaults (previous hardcoded values) apply.
    if entry.effectNode ~= nil and #entry.armEntries > 0 then
        entry.pipeEffects = buildSpsPipeEffectSet(entry.effectNode, entry.smokeNode, nil)
    end

    -- Per-arm effects (embedded i3d): each arm that resolved its own effect node
    -- gets an independent stream, so multiple arms on one tanker can each emit.
    -- [SPS 1.0.0.10.5] Smoke optional; per-arm <effects> params passed through.
    for _, armE in ipairs(entry.armEntries) do
        if armE.effectNode ~= nil then
            armE.pipeEffects = buildSpsPipeEffectSet(armE.effectNode, armE.smokeNode, armE.effectParams)
        end
    end

    -- Pipe couplings (data loaded for future use; no connection logic active)
    -- usedCouplingMountNodes guards against a single physical coupler registering
    -- more than one coupling. That happens when config-gated variants
    -- (cylinderedConfigIndex) cannot be resolved to an active config
    -- (getActiveConfigIndex returns nil), so every variant passes the gate and the
    -- same mount node is claimed twice. Two couplings on one node means two lay /
    -- connect activatables on one coupler — the "two pipes from one coupler" bug.
    local usedCouplingMountNodes = {}
    local couplingIndex = 0
    while true do
        local cKey = string.format(kp .. "slurryPipeSystem.pipeCouplings.pipeCoupling(%d)", couplingIndex)
        if not xmlFile:hasProperty(cKey) then break end
        local couplingId = xmlFile:getInt(cKey .. "#id", couplingIndex + 1)

        local cCfgIndexStr = xmlFile:getString(cKey .. "#cylinderedConfigIndex")
        if cCfgIndexStr ~= nil then
            local cfgType     = xmlFile:getString(cKey .. "#configType", "cylindered")
            local activeIndex = getActiveConfigIndex(cfgType)
            if activeIndex ~= nil and not configIndexMatches(cCfgIndexStr, activeIndex) then
                couplingIndex = couplingIndex + 1
                continue
            end
        end
        -- [SPS 1.0.1.8] Optional SECONDARY gate, same attributes as the fill-arm one (#configType2 / #configIndex2 /
        -- #configMode2 = require | exclude) - e.g. tower mixer coupler 1: pump mixer AND no pipe extension.
        local cCfg2Str = xmlFile:getString(cKey .. "#configIndex2")
        if cCfg2Str ~= nil then
            local cfg2Type = xmlFile:getString(cKey .. "#configType2", "cylindered")
            local cfg2Mode = xmlFile:getString(cKey .. "#configMode2", "require")
            local active2  = getActiveConfigIndex(cfg2Type)
            if active2 ~= nil then
                local matches2 = configIndexMatches(cCfg2Str, active2)
                if (cfg2Mode == "exclude" and matches2) or (cfg2Mode ~= "exclude" and not matches2) then
                    SlurryDebug.log(string.format(
                        "pipeCoupling id=%s dropped by secondary gate (configType2=%s index2=%s mode=%s active2=%s)",
                        tostring(couplingId), tostring(cfg2Type), tostring(cCfg2Str), tostring(cfg2Mode), tostring(active2)))
                    couplingIndex = couplingIndex + 1
                    continue
                end
            end
        end

        local mountNode = findLinkedNode(xmlFile:getString(cKey .. "#mountNodeName"))
        if mountNode ~= nil then
            -- Drop a duplicate that resolved to a mount node already claimed by an
            -- earlier coupling on THIS vehicle (config-gating bypass). Keep the first.
            if usedCouplingMountNodes[mountNode] ~= nil then
                SlurryDebug.log(string.format(
                    "registerVehicle: dropped duplicate coupling id=%s on mountNode already held by id=%s (%s)",
                    tostring(couplingId), tostring(usedCouplingMountNodes[mountNode]),
                    tostring(vehicle.configFileName)))
                couplingIndex = couplingIndex + 1
                continue
            end
            usedCouplingMountNodes[mountNode] = couplingId
            -- Find inNode and outNode children of the mountNode
            local inNode, outNode
            for i = 0, getNumOfChildren(mountNode) - 1 do
                local child = getChildAt(mountNode, i)
                local childName = getName(child)
                if childName == "inNode" then
                    inNode = child
                elseif childName == "outNode" then
                    outNode = child
                end
            end
            -- [SPS 1.0.2.2 IC] not direct children: the in / out nodes may sit on a moving part of the coupler (Kaweco
            -- Profi II SPS: on the clamp's hook bone, so a seated pipe follows the clamp) - look through the subtree
            if inNode == nil or outNode == nil then
                local function deep(node, name, depth)
                    for i = 0, getNumOfChildren(node) - 1 do
                        local child = getChildAt(node, i)
                        if getName(child) == name then return child end
                        if depth < 8 then
                            local found = deep(child, name, depth + 1)
                            if found ~= nil then return found end
                        end
                    end
                    return nil
                end
                -- [SPS 1.0.2.2 IC] <pipeCoupling socketNodeName="..."> : the coupler's moving parts are not under the mount
                -- node (Farmtech Supercis 800: the clamp rig sits beside it) - the in / out nodes are looked for under
                -- that node first (the clamp's hook bone), so a seated pipe follows the hook
                local socketRoot = findLinkedNode(xmlFile:getString(cKey .. "#socketNodeName"))
                if socketRoot ~= nil then
                    inNode  = inNode  or deep(socketRoot, "inNode", 0)
                    outNode = outNode or deep(socketRoot, "outNode", 0)
                end
                inNode  = inNode  or deep(mountNode, "inNode", 0)
                outNode = outNode or deep(mountNode, "outNode", 0)
            end
            local couplingEntry = {
                id                  = couplingId,
                mountNode           = mountNode,
                inNode              = inNode,
                outNode             = outNode,
                valveType           = xmlFile:getString(cKey .. "#valveType", SPS_VALVE_TYPE_MANUAL),
                flowDirection       = xmlFile:getString(cKey .. "#flowDirection", "BOTH"),
                maxPipeLength       = xmlFile:getFloat(cKey .. "#maxPipeLength", 6.0),
                fillUnitIndex       = xmlFile:getInt(cKey .. "#fillUnitIndex", 1),
                valveFromRearControl = xmlFile:getBool(cKey .. "#valveFromRearControl", false),
                connectorType       = xmlFile:getString(cKey .. "#connector", "male"),
                connectorAnimationId = xmlFile:getInt(cKey .. "#connectorAnimation"),
                valveAnimationId     = xmlFile:getInt(cKey .. "#valveAnimation"),
                -- [SPS 1.0.1.6] Name-based alternative: reference an animation
                -- from the vehicle's OWN <animations> block instead of an SPS
                -- couplerAnimations id. Name wins when both are declared.
                connectorAnimationName = xmlFile:getString(cKey .. "#connectorAnimationName"),
                valveAnimationName     = xmlFile:getString(cKey .. "#valveAnimationName"),
                isConnected         = false,
                connectedTarget     = nil,
                sourceEntry         = nil,
                -- [SPS] Per-coupler fillType restriction (e.g. BGA500's separate
                -- LIQUIDMANURE / DIGESTATE couplers on one shared storage). nil = no
                -- restriction declared in XML = unchanged legacy behaviour.
                fillType            = (function()
                    local ftName = xmlFile:getString(cKey .. "#fillType")
                    if ftName == nil then return nil end
                    return g_fillTypeManager:getFillTypeIndexByName(ftName)
                end)(),
                -- [SPS 1.0.0.9.25] Optional hydraulic head node: the highest point
                -- of this coupler's pipework. When present, gravity/head
                -- equalisation only flows while the DRIVING surface is above this
                -- node (a crest gravity cannot beat — no siphon for slurry).
                -- Absent = nil = no gate = unchanged legacy behaviour. Pumped
                -- (pressure) flow ignores it entirely.
                headHeightNode      = findLinkedNode(xmlFile:getString(cKey .. "#headHeightNodeName")),
            }
            -- Bind coupler animations if either id is declared on this coupling.
            if SPSCouplerAnimator ~= nil
            and (couplingEntry.connectorAnimationId ~= nil or couplingEntry.valveAnimationId ~= nil
                 or couplingEntry.connectorAnimationName ~= nil or couplingEntry.valveAnimationName ~= nil) then
                SPSCouplerAnimator.ensureLoaded(self.modDirectory)
                -- [SPS 1.0.1.6] Name-based (vanilla <animations>) wins over the
                -- SPS part-library id when both are declared.
                if couplingEntry.connectorAnimationName ~= nil then
                    couplingEntry.connectorAnim = SPSCouplerAnimator.bindVanilla(vehicle, couplingEntry.connectorAnimationName)
                elseif couplingEntry.connectorAnimationId ~= nil then
                    couplingEntry.connectorAnim = SPSCouplerAnimator.bind(couplingEntry.mountNode, couplingEntry.connectorAnimationId, localAnimLibrary)
                end
                if couplingEntry.valveAnimationName ~= nil then
                    couplingEntry.valveAnim = SPSCouplerAnimator.bindVanilla(vehicle, couplingEntry.valveAnimationName)
                elseif couplingEntry.valveAnimationId ~= nil then
                    couplingEntry.valveAnim = SPSCouplerAnimator.bind(couplingEntry.mountNode, couplingEntry.valveAnimationId, localAnimLibrary)
                end
                SlurryPipeManager.log("sprayer bind DIAG (vehicle): id=%s connIds=%s/%s bound=%s/%s",
                    tostring(couplingEntry.id), tostring(couplingEntry.connectorAnimationId), tostring(couplingEntry.valveAnimationId),
                    tostring(couplingEntry.connectorAnim ~= nil), tostring(couplingEntry.valveAnim ~= nil))
            end
            table.insert(entry.couplingEntries, couplingEntry)
        else
            -- [SPS 1.0.1.4] This was silent, and a coupler that fails to resolve
            -- is always a config/i3d authoring bug (config-gated entries were
            -- already skipped above). Say which one and on what vehicle.
            print(string.format(
                "[SPS] WARNING: pipeCoupling id=%s mountNodeName '%s' not found on %s — coupling skipped",
                tostring(couplingId), tostring(xmlFile:getString(cKey .. "#mountNodeName")),
                tostring(vehicle.configFileName)))
        end
        couplingIndex = couplingIndex + 1
    end

    -- Blockage nodes (dribble bar / spreader). Each may optionally name an animation,
    -- read here and played on block/clear if present, skipped if absent. A node named
    -- *Macerator is the central distributor: blocking it stops the whole bar. The
    -- macerator and centre node share a spot, so they are never both flagged.
    -- [SPS 1.0.1.4] Per-vehicle blockage tuning, read from the <blockageNodes>
    -- CONTAINER's attributes. updateBlockages has always consumed
    -- entry.blockageTuning, and every shipped config authors these attributes,
    -- but nothing ever populated the table — so every vehicle silently fell
    -- back to the globals and each machine's hand-tuned clog behaviour was
    -- discarded (found while fixing issue #26). Absent attribute -> nil -> the
    -- global default, exactly as the consumer's `or` chains expect.
    do
        local tKey = kp .. "slurryPipeSystem.blockageNodes"
        if xmlFile:hasProperty(tKey) then
            entry.blockageTuning = {
                baseChance        = xmlFile:getFloat(tKey .. "#baseChance",        nil),
                maceratorCrustMin = xmlFile:getFloat(tKey .. "#maceratorCrustMin", nil),
                maceratorChance   = xmlFile:getFloat(tKey .. "#maceratorChance",   nil),
                outletCrustMin    = xmlFile:getFloat(tKey .. "#outletCrustMin",    nil),
                outletCrustMinRaw = xmlFile:getFloat(tKey .. "#outletCrustMinRaw", nil),
                outletChance      = xmlFile:getFloat(tKey .. "#outletChance",      nil),
                dmBonus           = xmlFile:getFloat(tKey .. "#dmBonus",           nil),
            }
        end
    end

    local blockageIndex = 0
    while true do
        local bKey = string.format(kp .. "slurryPipeSystem.blockageNodes.blockageNode(%d)", blockageIndex)
        if not xmlFile:hasProperty(bKey) then break end

        -- Config gate (same pattern as fill arms / couplings). #workAreaConfigIndex is
        -- a 0-based active-config index (or comma list). #configType names the config
        -- (default "workArea" -> vehicle.configurations.workArea). When the active config
        -- does not match, skip this node so only ONE bar loads per config — not both.
        local bCfgIndexStr = xmlFile:getString(bKey .. "#workAreaConfigIndex")
        if bCfgIndexStr ~= nil then
            local bCfgType     = xmlFile:getString(bKey .. "#configType", "workArea")
            local bActiveIndex = getActiveConfigIndex(bCfgType)
            if bActiveIndex ~= nil and not configIndexMatches(bCfgIndexStr, bActiveIndex) then
                blockageIndex = blockageIndex + 1
                continue
            end
        end

        local nodeName = xmlFile:getString(bKey .. "#mountNodeName")
        local node     = findLinkedNode(nodeName)
        if node ~= nil then
            local isMacerator = (nodeName ~= nil and string.find(nodeName, "Macerator") ~= nil)
            table.insert(entry.blockageEntries, {
                node              = node,
                name              = nodeName,
                blockageAnimation = xmlFile:getString(bKey .. "#blockageAnimation"),
                blocked           = false,
                isMacerator       = isMacerator,
                -- Optional band parent (authored in the nodeTree) for the per-outlet
                -- work-area section. Absent on the macerator (it has no section).
                workAreaNodeName  = xmlFile:getString(bKey .. "#workAreaNode"),
                -- [SPS 1.0.2.0] Optional 1-based <groundReferenceNodes> index for this band's work area. Absent = the band
                -- takes the ground reference / fold limits of the NEAREST original sprayer area (see the band build).
                groundRefIndex    = xmlFile:getInt(bKey .. "#groundReferenceNodeIndex"),
            })
        else
            -- [SPS 1.0.1.4] Was silent; an unresolved blockage node is always an
            -- authoring bug once the config gate above has passed.
            print(string.format(
                "[SPS] WARNING: blockageNode mountNodeName '%s' not found on %s — blockage node skipped",
                tostring(nodeName), tostring(vehicle.configFileName)))
        end
        blockageIndex = blockageIndex + 1
    end
    if #entry.blockageEntries > 0 then
    end

    -- Spreader section bands.
    -- Each outlet blockage node may name a work-area parent (#workAreaNode) authored in
    -- the linked nodeTree; under that parent are workAreaStart / workAreaWidth /
    -- workAreaHeight. We clone the vehicle's existing sprayer work area's processing
    -- fields, swap in the band's three nodes, and append the band to
    -- spec_workArea.workAreas. The original full-width sprayer area is flagged
    -- (_spsOriginalSprayArea) so the work-area override stops spraying it — the bands
    -- then own the ground. A blocked outlet's band is skipped by the override, leaving a
    -- real unsprayed stripe at that lateral position. Built on server AND client (work
    -- areas exist on both; blocked state syncs via SPSBlockageEvent). No i3d nodes are
    -- created here — only existing authored nodes are referenced.
    do
        local waSpec = vehicle.spec_workArea
        if waSpec ~= nil and waSpec.workAreas ~= nil then
            -- Template = the vehicle's existing sprayer area (the full-width one). Flag
            -- every pre-existing sprayer area as the original so the override disables it.
            local template = nil
            for _, wa in ipairs(waSpec.workAreas) do
                if wa.functionName == "processSprayerArea" and wa._spsBlockageEntry == nil then
                    wa._spsOriginalSprayArea = true
                    if template == nil then template = wa end
                end
            end

            if template ~= nil then
                -- Child-by-name search scoped to a single band parent. The start/width/
                -- height names are shared across all bands, so they MUST be resolved
                -- under their own parent — never via the global findLinkedNode.
                local function findChildByName(root, wantName)
                    if root == nil or root == 0 then return nil end
                    if getName(root) == wantName then return root end
                    for ci = 0, getNumOfChildren(root) - 1 do
                        local f = findChildByName(getChildAt(root, ci), wantName)
                        if f ~= nil then return f end
                    end
                    return nil
                end

                -- The frame the vanilla sprayer area lives in (parent of its start node).
                -- Band parents authored in the nodeTree use coordinates in THIS frame
                -- (e.g. +18..-18 across the bar), so any band we have to link ourselves
                -- is linked here to get correct world positions.
                local frameParent = nil
                if template.start ~= nil then frameParent = getParent(template.start) end

                local built = 0
                for _, b in ipairs(entry.blockageEntries) do
                    if not b.isMacerator and b.workAreaNodeName ~= nil and b.workAreaNodeName ~= "" then
                        local parent = findLinkedNode(b.workAreaNodeName)
                        -- Fallback: the generic nodeTree linker only attaches a container's
                        -- children when the CONTAINER name matches a live vehicle node. If
                        -- the band parents were authored as the containers themselves (their
                        -- names are not live nodes), they were left in the loaded nodeTree.
                        -- Find them there and link them onto the vanilla work-area frame so
                        -- their authored coordinates resolve correctly — no specific i3d
                        -- nesting required.
                        if parent == nil and entry.nodeTreeRoot ~= nil and entry.nodeTreeRoot ~= 0 and frameParent ~= nil then
                            local found = findChildByName(entry.nodeTreeRoot, b.workAreaNodeName)
                            if found ~= nil then
                                removeFromPhysics(found)
                                link(frameParent, found)
                                addToPhysics(found)
                                table.insert(entry.linkedNodes, found)
                                parent = found
                            end
                        end
                        if parent ~= nil then
                            local startNode  = findChildByName(parent, "workAreaStart")
                            local widthNode  = findChildByName(parent, "workAreaWidth")
                            local heightNode = findChildByName(parent, "workAreaHeight")
                            if startNode ~= nil and widthNode ~= nil and heightNode ~= nil then
                                -- Shallow-copy the ENTIRE template work area so the band
                                -- inherits every field the engine/specs expect — including
                                -- the fold limits Foldable sets at load (foldMinLimit/
                                -- foldMaxLimit). Hand-picking fields missed those and
                                -- crashed Foldable.update ("nil < number") when a band went
                                -- active. Then override only the band-specific bits.
                                local band = {}
                                for k, v in pairs(template) do
                                    band[k] = v
                                end
                                band.start              = startNode
                                band.width              = widthNode
                                band.height             = heightNode
                                band.workWidth          = -1
                                band.lastProcessingTime = 0
                                band.lastWorkedHectares = 0
                                band.index              = nil  -- set after insert
                                -- The template was flagged as the original full-width area;
                                -- a section band must NOT carry that flag or the override
                                -- would disable it.
                                band._spsOriginalSprayArea = nil
                                band._spsLastActive        = nil
                                band._spsBlockageEntry     = b
                                band._spsSectionName       = b.workAreaNodeName
                                -- [SPS 1.0.2.0] The shallow copy above gave EVERY band the template's ground reference and
                                -- fold limits (the first area = the left bar). On a bar whose cover / mode animation moves
                                -- the ground reference nodes (Mastek dribble bar <-> splash plate) that meant: dribble mode ->
                                -- the splash band was always live; splash mode -> the template's reference is lifted, so no
                                -- band touched the ground and nothing spread. Each band now inherits from the vanilla area it
                                -- replaces = the original whose start node is nearest, or the explicit
                                -- <blockageNode groundReferenceNodeIndex="n"/>.
                                do
                                    local src = nil
                                    if b.groundRefIndex ~= nil and vehicle.getGroundReferenceNodeFromIndex ~= nil then
                                        local grn = vehicle:getGroundReferenceNodeFromIndex(b.groundRefIndex)
                                        if grn ~= nil then
                                            band.groundReferenceNode = grn
                                            band.requiresGroundContact = true
                                        end
                                    else
                                        local bx, by, bz = getWorldTranslation(startNode)
                                        local bestD = math.huge
                                        for _, wa in ipairs(waSpec.workAreas) do
                                            if wa._spsOriginalSprayArea == true and wa.start ~= nil then
                                                local ox, oy, oz = getWorldTranslation(wa.start)
                                                local d = (ox - bx) ^ 2 + (oy - by) ^ 2 + (oz - bz) ^ 2
                                                if d < bestD then bestD = d; src = wa end
                                            end
                                        end
                                    end
                                    if src ~= nil then
                                        band.groundReferenceNode   = src.groundReferenceNode
                                        band.requiresGroundContact = src.requiresGroundContact
                                        band.onlyActiveWhenLowered = src.onlyActiveWhenLowered
                                        band.foldMinLimit          = src.foldMinLimit
                                        band.foldMaxLimit          = src.foldMaxLimit
                                    end
                                end
                                table.insert(waSpec.workAreas, band)
                                band.index = #waSpec.workAreas
                                if vehicle.updateWorkAreaWidth ~= nil then
                                    vehicle:updateWorkAreaWidth(band.index)
                                end
                                if waSpec.workAreaByType ~= nil then
                                    if waSpec.workAreaByType[band.type] == nil then
                                        waSpec.workAreaByType[band.type] = {}
                                    end
                                    table.insert(waSpec.workAreaByType[band.type], band)
                                end
                                b.workArea = band
                                built = built + 1
                                local wx, wy, wz = getWorldTranslation(startNode)
                            else
                                -- [SPS 1.0.1.6] Was silent. The band parent resolved but its
                                -- children are misnamed — field case: the Abbey authored
                                -- workAreaStart1/Width1/Height1 (vanilla-style suffixed names)
                                -- under workArea01; SPS requires the exact unsuffixed trio.
                                print(string.format(
                                    "[SPS] WARNING: blockage section '%s' on %s found its parent but not all of workAreaStart/workAreaWidth/workAreaHeight under it (start=%s width=%s height=%s) — section band skipped",
                                    tostring(b.workAreaNodeName), tostring(vehicle.configFileName),
                                    tostring(startNode ~= nil), tostring(widthNode ~= nil), tostring(heightNode ~= nil)))
                            end
                        else
                        end
                    end
                end

                if built > 0 then
                    vehicle._spsHasSectionBands = true
                end
            else
            end
        end
    end

    -- [SPS 1.0.1.8] Pipe holders: stow racks for the physical pipes (William 2026-10-18/19, profi2 side rails).
    -- <pipeHolders><pipeHolder id="1" nodeName="SPS_pipeHolder01" radius="1.0"/></pipeHolders>
    -- The holder node's CHILDREN are its slots - placements captured in GIANTS Editor (placementPipes/
    -- SPS_PipePlacement.lua): slurryNN / waterNN groups holding p01..pNN point transforms. Optional explicit
    -- <placement node="water01" pipes="WATER MILK"/> children override the discovery. radius = how close the pipe's
    -- middle must be to the holder node to offer "stow". Model + rules: SPSM_PhysPipes (family-exclusive per holder).
    entry.pipeHolderEntries = entry.pipeHolderEntries or {}
    self:readPipeHolders(xmlFile, kp .. "slurryPipeSystem.pipeHolders", vehicle, entry, findLinkedNode)   -- [SPS 2026-11-09] shared with the liquid lane (550 bowser)

    -- [SPS 1.0.1.8] Docking station holders (William 2026-10-19): a frame on the vehicle where the carried SPS Docking
    -- Station is placed by hand (SPSDockingStation:spsDsStow). <dockingStationHolders><dockingStationHolder id="1"
    -- nodeName="dockingStationPosition" radius="1.5"/>: the node = where the station's ROOT goes (its base; +Z = its
    -- coupling side), radius = how close the held station's base must be to offer "place". One station per holder.
    entry.dsHolderEntries = entry.dsHolderEntries or {}
    local dhIndex = 0
    while true do
        local dhKey = string.format(kp .. "slurryPipeSystem.dockingStationHolders.dockingStationHolder(%d)", dhIndex)
        if not xmlFile:hasProperty(dhKey) then break end
        local dhName = xmlFile:getString(dhKey .. "#nodeName")
        -- [SPS 1.0.1.8] config gate (README 01 §13)
        local dhGated = not self:configGatePasses(vehicle, xmlFile, dhKey)
        local dhNode = (not dhGated) and findLinkedNode(dhName) or nil
        if dhGated then
            spsInfo(string.format("[SPS] dockingStationHolder id=%d '%s' not in this configuration of %s - skipped",
                xmlFile:getInt(dhKey .. "#id", dhIndex + 1), tostring(dhName), tostring(vehicle.configFileName)))
            entry.gatedHolderNodes = entry.gatedHolderNodes or {}
            table.insert(entry.gatedHolderNodes, findLinkedNode(dhName))
        elseif dhNode ~= nil then
            local dh = {
                id      = xmlFile:getInt(dhKey .. "#id", dhIndex + 1),
                node    = dhNode,
                vehicle = vehicle,
                radius  = xmlFile:getFloat(dhKey .. "#radius", 1.5),
                station = nil,
            }
            spsInfo(string.format("[SPS] dockingStationHolder id=%d '%s' on %s", dh.id, tostring(dhName), tostring(vehicle.configFileName)))
            table.insert(entry.dsHolderEntries, dh)
            table.insert(self.dsHolderEntries, dh)
        else
            print(string.format("[SPS] WARNING: dockingStationHolder id=%d nodeName '%s' not found for %s - holder skipped",
                dhIndex + 1, tostring(dhName), tostring(vehicle.configFileName)))
        end
        dhIndex = dhIndex + 1
    end

    -- [SPS 1.0.1.8] a holder of an option the vehicle was not bought with also loses its SPS visuals (rack / frame)
    self:hideGatedHolderBranches(entry)

    -- [SPS 1.0.1.8] <physicalModeHide>: parts hidden while physical pipes are in use (SPSM_PhysPipes)
    entry.physModeHide = self:readPhysModeHide(xmlFile, kp, vehicle.components, vehicle.configFileName, vehicle)
    self:applyPhysModeHide(entry.physModeHide)

    -- Rubber boot ports
    local rbpIndex = 0
    while true do
        local rbpKey = string.format(kp .. "slurryPipeSystem.rubberBootPorts.rubberBootPort(%d)", rbpIndex)
        if not xmlFile:hasProperty(rbpKey) then break end

        -- Optional config gate (mirrors fillArm/pipeCoupling). #cylinderedConfigIndex
        -- is the 0-based active index(es) (comma list ok); #configType names the
        -- configuration (default "cylindered"). Lets a boot port be hidden unless its
        -- config is fitted (e.g. design8 dockingFunnelStation). Additive: ports with
        -- no gate attr behave exactly as before (always present).
        local rbpCfgIndexStr = xmlFile:getString(rbpKey .. "#cylinderedConfigIndex")
        if rbpCfgIndexStr ~= nil then
            local cfgType     = xmlFile:getString(rbpKey .. "#configType", "cylindered")
            local activeIndex = getActiveConfigIndex(cfgType)
            if activeIndex ~= nil and not configIndexMatches(rbpCfgIndexStr, activeIndex) then
                rbpIndex = rbpIndex + 1
                continue
            end
        end

        local rbpId        = xmlFile:getInt(rbpKey .. "#id", rbpIndex + 1)
        local rbpLowerNode = findLinkedNode(xmlFile:getString(rbpKey .. "#lowerNodeName"))
        local rbpUpperNode = findLinkedNode(xmlFile:getString(rbpKey .. "#upperNodeName"))
        if rbpLowerNode ~= nil and rbpUpperNode ~= nil then
            local rbpEntry = {
                id            = rbpId,
                lowerNode     = rbpLowerNode,
                upperNode     = rbpUpperNode,
                vehicle       = vehicle,
                valveType     = xmlFile:getString(rbpKey .. "#valveType", SPS_VALVE_TYPE_NONE),
                fillUnitIndex = xmlFile:getInt(rbpKey .. "#fillUnitIndex", 1),
                valveOpen     = false,
                -- [SPS 1.0.2.0] vehicle animations held open while a fill arm is connected to this port
                -- (tickBootPortAnimations; shared valves via the demand counter)
                armAnimationNames = SlurryPipeManager.splitAnimationNames(xmlFile:getString(rbpKey .. "#armAnimations")),
            }
            -- [SPS 1.0.1.8] skinned rubber boot (docking station): bootFollowNodeName = the node (holding the rim
            -- bone) that locks onto the fill-arm tip; bootBaseBoneName = optional base bone (SPSBootDeform)
            if SPSBootDeform ~= nil then
                local followNode = findLinkedNode(xmlFile:getString(rbpKey .. "#bootFollowNodeName"))
                local baseBone   = findLinkedNode(xmlFile:getString(rbpKey .. "#bootBaseBoneName"))
                if followNode ~= nil then
                    SPSBootDeform.attachNodes(rbpEntry, followNode, baseBone, tostring(vehicle.configFileName))
                end
            end
            table.insert(entry.rubberBootPortEntries, rbpEntry)
            table.insert(self.rubberBootPortEntries, rbpEntry)
        else
        end
        rbpIndex = rbpIndex + 1
    end

    -- Pump controls (TSA-style all-in-one rear node — UNCHANGED, uses #nodeName)
    local pcIndex = 0
    while true do
        local pcKey = string.format(kp .. "slurryPipeSystem.pumpControls.pumpControl(%d)", pcIndex)
        if not xmlFile:hasProperty(pcKey) then break end
        local pcId     = xmlFile:getInt(pcKey .. "#id", pcIndex + 1)
        local pcRadius = xmlFile:getFloat(pcKey .. "#radius", 1.5)
        local pcNode   = findLinkedNode(xmlFile:getString(pcKey .. "#nodeName"))
        if pcNode ~= nil then
            table.insert(entry.pumpControlEntries, { id = pcId, node = pcNode, radius = pcRadius, vehicle = vehicle })
        else
        end
        pcIndex = pcIndex + 1
    end

    -- [SPS 1.0.2.0] Animation controls: walk-up node that plays one vehicle animation forward / back
    -- (Kotte TSA spout swing, X at the node). See SPSAnimationControlActivatable.
    entry.animationControlEntries = {}
    local acIndex = 0
    while true do
        local acKey = string.format(kp .. "slurryPipeSystem.animationControls.animationControl(%d)", acIndex)
        if not xmlFile:hasProperty(acKey) then break end
        local acNode = findLinkedNode(xmlFile:getString(acKey .. "#nodeName"))
        local acAnim = xmlFile:getString(acKey .. "#animation")
        if acNode ~= nil and acAnim ~= nil then
            table.insert(entry.animationControlEntries, {
                id           = xmlFile:getInt(acKey .. "#id", acIndex + 1),
                node         = acNode,
                radius       = xmlFile:getFloat(acKey .. "#radius", 1.5),
                animName     = acAnim,
                textForward  = xmlFile:getString(acKey .. "#textForward"),
                textBackward = xmlFile:getString(acKey .. "#textBackward"),
            })
        else
            print(string.format("[SPS] WARNING: animationControl id=%s on %s skipped - node '%s' / animation '%s'",
                tostring(xmlFile:getInt(acKey .. "#id", acIndex + 1)), tostring(vehicle.configFileName),
                tostring(xmlFile:getString(acKey .. "#nodeName")), tostring(acAnim)))
        end
        acIndex = acIndex + 1
    end
    -- [SPS 1.0.2.0] <drawbarSuspension> (SPSM_Drawbar.lua)
    if self.parseDrawbarSuspension ~= nil then self:parseDrawbarSuspension(entry, xmlFile, kp, findLinkedNode) end
    -- [SPS 1.0.2.0] <pressureGauges> (SPSM_Gauges.lua) - after the couplings / fill arms it binds to
    if self.parseGauges ~= nil then self:parseGauges(entry, xmlFile, kp, findLinkedNode) end

    -- Outside controls (one node, per-item flags). PTO prompt is gated by tractor
    -- capability; direction prompt relocates the cab fill/empty control to the node.
    entry.outsideControlEntries = {}
    local ocIndex = 0
    while true do
        local ocKey = string.format(kp .. "slurryPipeSystem.outsideControls.outsideControl(%d)", ocIndex)
        if not xmlFile:hasProperty(ocKey) then break end
        local ocId        = xmlFile:getInt(ocKey .. "#id", ocIndex + 1)
        local ocRadius    = xmlFile:getFloat(ocKey .. "#radius", 1.5)
        local ocPto       = xmlFile:getBool(ocKey .. "#pto", false)
        local ocDirection = xmlFile:getBool(ocKey .. "#direction", false)
        -- [SPS 1.0.1.6] Hydraulic changeover as a store option. A tanker sold
        -- with BOTH a manual changeover (walk-up, this outside control) and a
        -- hydraulic changeover configuration can declare which configuration
        -- indices move the DIRECTION control into the cab:
        --   cabDirectionConfigIndex : comma-separated 0-based active-config
        --                             indices (same convention as fillArm /
        --                             pipeCoupling gates)
        --   cabDirectionConfigType  : configuration name (default "design")
        -- When the active config matches, this control's direction flag is
        -- cleared — vehicleHasOutsideDirectionControl then reports false and
        -- the cab SPS_TOGGLE_DIRECTION action registers exactly as on any
        -- cab-controlled tanker (including its hydraulics-connected gate, which
        -- is semantically right for a hydraulic changeover). PTO on this
        -- control is unaffected. Resolved once per registration; store
        -- configurations are fixed for the vehicle instance.
        if ocDirection then
            local ocCabCfgStr = xmlFile:getString(ocKey .. "#cabDirectionConfigIndex")
            if ocCabCfgStr ~= nil then
                local ocCabCfgType = xmlFile:getString(ocKey .. "#cabDirectionConfigType", "design")
                local ocActiveIdx  = getActiveConfigIndex(ocCabCfgType)
                if ocActiveIdx ~= nil and configIndexMatches(ocCabCfgStr, ocActiveIdx) then
                    ocDirection = false
                    print(string.format(
                        "[SPS] outsideControl id=%s on %s: direction control moved to the CAB (%s config %d matches '%s')",
                        tostring(ocId), tostring(vehicle.configFileName),
                        tostring(ocCabCfgType), ocActiveIdx, tostring(ocCabCfgStr)))
                end
            end
        end
        local ocNode      = findLinkedNode(xmlFile:getString(ocKey .. "#mountNodeName"))
        if ocNode ~= nil then
            table.insert(entry.outsideControlEntries, { id = ocId, node = ocNode, radius = ocRadius, pto = ocPto, direction = ocDirection, vehicle = vehicle })
        else
            -- [SPS 1.0.1.4] Was a commented-out print; an unresolved outside
            -- control is always an authoring bug.
            print(string.format(
                "[SPS] WARNING: outsideControl id=%s mountNodeName '%s' not found on %s — control skipped",
                tostring(ocId), tostring(xmlFile:getString(ocKey .. "#mountNodeName")),
                tostring(vehicle.configFileName)))
        end
        ocIndex = ocIndex + 1
    end
	
	-- Optional spreader animation, driven by SPS discharge state (not turnOn)
    entry.spreaderAnimationName = xmlFile:getString(kp .. "slurryPipeSystem.spreaderAnimation#name")
    -- [SPS 1.0.1.6] Optional rear-valve animation from the vehicle's own
    -- <animations>, driven by the SPS spreader valve. Convention: time 0 =
    -- closed, time 1 = open. Played on every toggle, snapped closed at
    -- registration (the valve state is not savegame-persisted and always
    -- starts closed). See updateSpreaderValveAnimation (SPSM_Spreader).
    entry.spreaderValveAnimationName = xmlFile:getString(kp .. "slurryPipeSystem.spreaderValveAnimation#name")

    -- [SPS 1.0.1.6] Disarm any movingTool that drives an SPS-owned animation.
    -- Modders keep the movingTool in their XML so the SAME file works without
    -- SPS (manual axis control of the valve/lever); with SPS registered, two
    -- drivers on one animation fight on three fronts: manual input desyncs the
    -- visual from state.spreaderValveOpen, the tool's saved #animationTime
    -- restores a stale pose at load, and Cylindered's MP join stream reasserts
    -- the tool's stale curAnimTime over the SPS pose. Setting tool.isActive =
    -- false is vanilla's own kill switch (getIsMovingToolActive = isActive AND
    -- hasRequiredConfigurations, Cylindered.lua): input and movement stop, but
    -- the tool STAYS in spec.movingTools so read/writeStream stay symmetric —
    -- never remove it from the list. Runs on every peer at registration, so
    -- all machines disarm identically.
    do
        local ownedAnims = {}
        if entry.spreaderValveAnimationName ~= nil then ownedAnims[entry.spreaderValveAnimationName] = "spreaderValveAnimation" end
        if entry.directionAnimationName ~= nil then ownedAnims[entry.directionAnimationName] = "directionAnimation" end
        local cylSpec = vehicle.spec_cylindered
        if next(ownedAnims) ~= nil and cylSpec ~= nil and cylSpec.movingTools ~= nil then
            for _, tool in ipairs(cylSpec.movingTools) do
                if tool.animName ~= nil and ownedAnims[tool.animName] ~= nil and tool.isActive ~= false then
                    tool.isActive = false
                    print(string.format(
                        "[SPS] movingTool driving animation '%s' on %s disarmed — the animation is SPS-driven (%s); manual axis control remains for players without SPS",
                        tostring(tool.animName), tostring(vehicle.configFileName), tostring(ownedAnims[tool.animName])))
                end
            end
        end
        -- [SPS 1.0.1.6] Same disarm for the FOLDABLE system. A pre-SPS tanker may
        -- drive an SPS-owned animation through <foldable> (field case: the Abbey
        -- built its changeover lever as foldingPart animationName="unfolding" with
        -- "Toggle Pump Mode" texts — its standalone pump-mode mechanic). With SPS
        -- registered, the cab fold key (X) would swing the lever with NO effect on
        -- SPS direction, then the real SPS toggle plays the same animation from a
        -- now-wrong pose — visual state ends up inverted. Wrap the instance's
        -- getIsFoldAllowed to refuse with a proper warning, so X tells the player
        -- WHY instead of lying. Vanilla shows the returned warning itself
        -- (Foldable.lua:1832/:1898). AI keeps vanilla behaviour (SPS AI-gate
        -- convention). Without SPS nothing runs and the fold lever works as
        -- authored — one XML for both audiences, like the movingTool disarm.
        if next(ownedAnims) ~= nil and vehicle.spec_foldable ~= nil
        and vehicle.spec_foldable.foldingParts ~= nil
        and vehicle.getIsFoldAllowed ~= nil
        and not vehicle._spsFoldGateInstalled then
            local foldOwned = nil
            for _, fp in ipairs(vehicle.spec_foldable.foldingParts) do
                if fp.animationName ~= nil and ownedAnims[fp.animationName] ~= nil then
                    foldOwned = fp.animationName
                    break
                end
            end
            if foldOwned ~= nil then
                vehicle._spsFoldGateInstalled = true
                local origGetIsFoldAllowed = vehicle.getIsFoldAllowed
                vehicle.getIsFoldAllowed = function(v, direction, onAiTurnOn)
                    if SlurryPipeSystemOverride ~= nil
                    and SlurryPipeSystemOverride.isAIControlled ~= nil
                    and SlurryPipeSystemOverride.isAIControlled(v) then
                        return origGetIsFoldAllowed(v, direction, onAiTurnOn)
                    end
                    return false, g_i18n:getText("warning_spsFoldIsSpsControlled")
                end
                -- Also hide the fold key from the in-game help menu. Vanilla only shows the fold
                -- action while getIsFoldActionAllowed() is true (Foldable.updateActionEventFold,
                -- run on every client update tick), and nothing else reads it, so this only
                -- affects the HUD entry. AI keeps vanilla behaviour, as above.
                local origGetIsFoldActionAllowed = vehicle.getIsFoldActionAllowed
                if origGetIsFoldActionAllowed ~= nil then
                    vehicle.getIsFoldActionAllowed = function(v)
                        if SlurryPipeSystemOverride ~= nil
                        and SlurryPipeSystemOverride.isAIControlled ~= nil
                        and SlurryPipeSystemOverride.isAIControlled(v) then
                            return origGetIsFoldActionAllowed(v)
                        end
                        return false
                    end
                end
                -- The fold animation IS the changeover lever: its toggleCover limits now apply
                -- to the SPS direction (SPSM_Flow installCoverGate). <pump allowCoverInPressure="true"/>: the
                -- gate still runs, but so that the fold limits never block the cover (either mode).
                if ownedAnims[foldOwned] == "directionAnimation" then
                    self:installCoverGate(vehicle, entry.allowCoverInPressure == true)
                end
                print(string.format(
                    "[SPS] foldable driving animation '%s' on %s disarmed — the animation is SPS-driven (%s); fold control remains for players without SPS",
                    tostring(foldOwned), tostring(vehicle.configFileName), tostring(ownedAnims[foldOwned])))
            end
        end
        -- [SPS 1.0.1.6] Same disarm for the TURN-ON system. A pre-SPS tanker may
        -- open its rear valve with vanilla turn-on via
        -- <turnOnVehicle><turnedAnimation name="..."/> (field case: the Abbey
        -- tankers — the valve opens when the tanker is turned on in base game).
        -- With SPS registered the pump toggle goes through setIsTurnedOn, so
        -- vanilla plays that same animation on every pump start/stop and the
        -- valve visibly opens with the pump while state.spreaderValveOpen says
        -- closed. TurnOnVehicle keeps it as spec.turnOnAnimation (client only,
        -- TurnOnVehicle.lua:144) and reads that table at play time in
        -- onTurnedOn/onTurnedOff (:304/:325); nothing else reads or streams it,
        -- so clearing it is a complete disarm. The looping <turnedOnAnimation>
        -- list (:150, driven from onUpdate :223) is filtered the same way.
        -- Without SPS nothing runs and the valve opens on turn-on as authored.
        local tovSpec = vehicle.spec_turnOnVehicle
        if next(ownedAnims) ~= nil and tovSpec ~= nil then
            if tovSpec.turnOnAnimation ~= nil and ownedAnims[tovSpec.turnOnAnimation.name] ~= nil then
                print(string.format(
                    "[SPS] turnedAnimation '%s' on %s disarmed — the animation is SPS-driven (%s); turn-on still plays it for players without SPS",
                    tostring(tovSpec.turnOnAnimation.name), tostring(vehicle.configFileName),
                    tostring(ownedAnims[tovSpec.turnOnAnimation.name])))
                tovSpec.turnOnAnimation = nil
            end
            if tovSpec.turnedOnAnimations ~= nil then
                for i = #tovSpec.turnedOnAnimations, 1, -1 do
                    local toa = tovSpec.turnedOnAnimations[i]
                    if toa.name ~= nil and ownedAnims[toa.name] ~= nil then
                        print(string.format(
                            "[SPS] turnedOnAnimation '%s' on %s disarmed — the animation is SPS-driven (%s)",
                            tostring(toa.name), tostring(vehicle.configFileName), tostring(ownedAnims[toa.name])))
                        table.remove(tovSpec.turnedOnAnimations, i)
                    end
                end
            end
        end
    end
    entry.spreaderAnimationStopDelay = xmlFile:getFloat(kp .. "slurryPipeSystem.spreaderAnimation#stopDelay", 2.0) * 1000
    entry._spreadAnimOn = false
    entry._spreadAnimTail = nil
    if entry.spreaderAnimationName ~= nil then
    end
	
    -- [SPS MIXED INTEROP] Keep the vanilla FillTrigger ENABLED.
    -- A vehicle's fillTrigger has sourceObject = itself, so it is the vanilla path by
    -- which ANOTHER vehicle loads FROM this one (R prompt via addFillUnitTrigger, and
    -- fillVehicle pumps source->vehicle). Setting isEnabled=false early-outs
    -- fillTriggerCallback for every entering vehicle, so no one — including plain
    -- non-SPS tankers — can load from an SPS vessel (e.g. the FRC65 nurse tank).
    -- Per-fillable gating is already done by the init.lua FillTrigger hook
    -- (getIsActivatable/fillVehicle keyed on spsBlocksFillable): SPS fillables are
    -- blocked and must use the pipe/arm, while non-SPS and AI pass through. Leaving the
    -- trigger enabled therefore restores non-SPS R-loading without letting SPS players
    -- bypass the pipe system.
    if vehicle.spec_fillTriggerVehicle ~= nil
    and vehicle.spec_fillTriggerVehicle.fillTrigger ~= nil then
        vehicle.spec_fillTriggerVehicle.fillTrigger.isEnabled = true
    end

    -- Create proximity activatables for each coupling
    entry.pipeActivatables  = {}
    entry.chainActivatables = {}
    for _, coupling in ipairs(entry.couplingEntries) do
        if coupling.mountNode ~= nil then
            local pipeAct  = SPSPipeActivatable.new(vehicle, coupling)
            table.insert(entry.pipeActivatables, pipeAct)
            SlurryPipeManager.gateAdd(pipeAct)
            local chainAct = SPSChainActivatable.new(nil, 0, coupling)
            coupling.chainActivatable = chainAct
            table.insert(entry.chainActivatables, chainAct)
            SlurryPipeManager.gateAdd(chainAct)
        end
    end

    -- Create pump control activatables for rear-control nodes (TSA-style, unchanged)
    entry.pumpControlActivatables = {}
    for _, pc in ipairs(entry.pumpControlEntries) do
        local pca = SPSPumpControlActivatable.new(vehicle, pc.node, pc.radius)
        table.insert(entry.pumpControlActivatables, pca)
        SlurryPipeManager.gateAdd(pca)
    end

    -- [SPS 1.0.2.0] Animation controls (one activatable per node)
    entry.animationControlActivatables = {}
    if SPSAnimationControlActivatable ~= nil then
        for _, ac in ipairs(entry.animationControlEntries or {}) do
            local aca = SPSAnimationControlActivatable.new(vehicle, ac.node, ac.radius, ac.animName, ac.textForward, ac.textBackward)
            table.insert(entry.animationControlActivatables, aca)
            SlurryPipeManager.gateAdd(aca)
        end
    end

    -- Create the merged outside-control activatable(s) (PTO + direction on one node)
    entry.outsideControlActivatables = {}
    for _, oc in ipairs(entry.outsideControlEntries) do
        local act = SPSOutsideControlActivatable.new(vehicle, oc.node, oc.radius, oc.pto, oc.direction)
        table.insert(entry.outsideControlActivatables, act)
        SlurryPipeManager.gateAdd(act)
    end

    -- Walk-up, hold-to-clear activatables, one per blockage node (outlets + macerator).
    -- They only appear while their node is blocked, and only clear once the bar is
    -- stopped (see canClearBlockage).
    entry.blockageActivatables = {}
    if SPSBlockageActivatable ~= nil
    and g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        for _, b in ipairs(entry.blockageEntries) do
            if b.node ~= nil then
                local ba = SPSBlockageActivatable.new(vehicle, b)
                table.insert(entry.blockageActivatables, ba)
                SlurryPipeManager.gateAdd(ba)
            end
        end
    end

    -- Walk-up, hold-to-repair activatable for a snapped shear bolt, hosted on the
    -- outside-control node (same node the player uses for outside PTO/direction). If
    -- the tanker has no outside-control node, fall back to a pump-control node. Only
    -- ever appears while the bolt is snapped (vac tanks only — see SPSShearBolt).
    entry.shearBoltActivatables = {}
    if entry.shearBolt == true
    and SPSShearBoltActivatable ~= nil
    and g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        local hostNodes = {}
        for _, oc in ipairs(entry.outsideControlEntries) do
            if oc.node ~= nil then table.insert(hostNodes, { node = oc.node, radius = oc.radius }) end
        end
        if #hostNodes == 0 then
            for _, pc in ipairs(entry.pumpControlEntries) do
                if pc.node ~= nil then table.insert(hostNodes, { node = pc.node, radius = pc.radius }) end
            end
        end
        for _, h in ipairs(hostNodes) do
            local sba = SPSShearBoltActivatable.new(vehicle, h.node, h.radius)
            table.insert(entry.shearBoltActivatables, sba)
            SlurryPipeManager.gateAdd(sba)
        end
        if SPSShearBolt ~= nil and SPSShearBolt.DEBUG and SPSShearBolt.dbg ~= nil then
            SPSShearBolt.dbg(string.format("repair activatable: created %d on %s (%d outsideControl, %d pumpControl host nodes)",
                #entry.shearBoltActivatables, tostring(vehicle.configFileName),
                #entry.outsideControlEntries, #entry.pumpControlEntries))
        end
    elseif SPSShearBolt ~= nil and SPSShearBolt.DEBUG and SPSShearBolt.dbg ~= nil then
        if entry.shearBolt ~= true then
            SPSShearBolt.dbg("repair activatable NOT created — <shearBolt bolt=\"true\"/> not set for "
                .. tostring(vehicle.configFileName) .. " (this vehicle has no shear bolt)")
        else
            SPSShearBolt.dbg("repair activatable NOT created — SPSShearBoltActivatable is nil (is SPSShearBoltActivatable.lua sourced in modDesc?)")
        end
    end

    -- Load engine loop sound for selfPowered vehicles
    entry.engineLoopSample = nil
    if entry.selfPowered and vehicle.isClient then
        local soundKey = kp .. "slurryPipeSystem.sounds.engineLoop"
        if xmlFile:hasProperty(soundKey) then
            -- Inject the SPS nodeTree node into vehicle.i3dMappings so
            -- loadSampleFromXML can resolve the engineLoop linkNode (e.g.
            -- exhaustNode). That node lives in the injected SPS nodeTree, not the
            -- vehicle's own i3d, so the vanilla name lookup would otherwise fail
            -- and the engine logs "Index not found: <linkNode>". Mirrors the
            -- sibling registration path. The mapping value must be a table
            -- { nodeId, rootNode }; a bare integer is treated as a child-index path.
            if vehicle.i3dMappings ~= nil then
                local linkNodeName = xmlFile:getString(soundKey .. "#linkNode")
                if linkNodeName ~= nil then
                    local foundNode = findLinkedNode(linkNodeName)
                    if foundNode ~= nil then
                        vehicle.i3dMappings[linkNodeName] = { nodeId = foundNode, rootNode = vehicle.rootNode }
                    end
                end
            end
            entry.engineLoopSample = g_soundManager:loadSampleFromXML(
                xmlFile, kp .. "slurryPipeSystem.sounds", "engineLoop",
                vehicle.baseDirectory, vehicle.components, 0,
                AudioGroup.VEHICLE, vehicle.i3dMappings, vehicle)
            if entry.engineLoopSample ~= nil then
            else
            end
        end
    end

    -- Vacuum pump sounds: slurry01 while filling, slurry02 when full (then back to
    -- slurry01 when emptying). Samples reference base-game sound TEMPLATES by name
    -- (requiresFile=false), so nothing is copied and no base file is edited. Only on
    -- vacuum tanks; play/stop is driven per-tick by updatePumpSounds.
    entry.vacPumpFilling   = nil
    entry.vacPumpFull      = nil
    entry.vacFullThreshold = 0.99
    entry._vacSoundState   = "off"
    entry.vacFullAnimationName = nil   -- [SPS 1.0.2.0] <sounds fullAnimation="...">: float ball up at the full threshold (SPSM_Flow updatePumpSounds)
    if vehicle.isClient and xmlFile:getString(kp .. "slurryPipeSystem.pump#pumpType") == "vacuum" then
        local sndKey = kp .. "slurryPipeSystem.sounds"
        entry.vacFullThreshold = xmlFile:getFloat(sndKey .. "#fullThreshold", 0.99)
        local fullAnim = xmlFile:getString(sndKey .. "#fullAnimation")
        if fullAnim ~= nil and fullAnim ~= "" then
            if vehicle.getAnimationExists ~= nil and vehicle:getAnimationExists(fullAnim) then
                entry.vacFullAnimationName = fullAnim
            else
                print(string.format("[SPS] WARNING: sounds#fullAnimation '%s' is not an animation of %s", tostring(fullAnim), tostring(vehicle.configFileName)))
            end
        end
        if xmlFile:hasProperty(sndKey .. ".vacPumpFilling") then
            entry.vacPumpFilling = g_soundManager:loadSampleFromXML(
                xmlFile, sndKey, "vacPumpFilling",
                vehicle.baseDirectory, vehicle.components, 0,
                AudioGroup.VEHICLE, vehicle.i3dMappings, vehicle, false)
        end
        if xmlFile:hasProperty(sndKey .. ".vacPumpFull") then
            entry.vacPumpFull = g_soundManager:loadSampleFromXML(
                xmlFile, sndKey, "vacPumpFull",
                vehicle.baseDirectory, vehicle.components, 0,
                AudioGroup.VEHICLE, vehicle.i3dMappings, vehicle, false)
        end
        if entry.vacPumpFilling ~= nil or entry.vacPumpFull ~= nil then
        end
    end

    -- Gravity-flow sound (slurry leaving through a pipe / coupler without the pump: gravity, leaks). Optional per tanker
    -- as <sounds><gravityFlow .../></sounds>; without it SPSFillSound loads sounds/spsGravityFlowSound.xml on first use.
    entry.gravityFlowSample = nil
    entry._gravityFlowTried = nil
    if vehicle.isClient and xmlFile:hasProperty(kp .. "slurryPipeSystem.sounds.gravityFlow") then
        entry.gravityFlowSample = g_soundManager:loadSampleFromXML(
            xmlFile, kp .. "slurryPipeSystem.sounds", "gravityFlow",
            vehicle.baseDirectory, vehicle.components, 0,
            AudioGroup.VEHICLE, vehicle.i3dMappings, vehicle)
        entry._gravityFlowTried = entry.gravityFlowSample ~= nil or nil
    end

    -- Build sourceEntry now so chain termini and conduit resolution can use it.
    -- fillUnitIndex comes from first arm (if any) or first coupling.
    if vehicle.spec_fillVolume ~= nil then
        local fillUnitIndex = 1
        if #entry.armEntries > 0 then
            fillUnitIndex = entry.armEntries[1].fillUnitIndex
        elseif #entry.couplingEntries > 0 then
            fillUnitIndex = entry.couplingEntries[1].fillUnitIndex
        end
        local builtSource = SlurryNodeUtil.buildFillVolumeSource(vehicle, fillUnitIndex)
        if builtSource ~= nil then
            entry.sourceEntry = builtSource
            table.insert(self.sourceEntries, builtSource)
            for _, c in ipairs(entry.couplingEntries) do
                c.sourceEntry = builtSource
            end
        end
    end

    -- Create conduit HUD extension if this is a conduit pump and client-side
    entry.hudExtension = nil
    if entry.conduit and vehicle.isClient and SPSConduitHUDExtension ~= nil then
        entry.hudExtension = SPSConduitHUDExtension.new(vehicle)
    end

    -- Agitator: optional tip node declared in fillPoints.xml
    -- Works for any vehicle type — no specialization required
    entry.agitatorTipNode = nil
    entry.agitatorIsActive = false
    -- [SPS CRUST v1.0.0.10.2] Per-vehicle mixing speed. 1.0 = baseline
    -- (CRUST_MIX_HOURS to clear a full crust); 2.0 = twice as fast, i.e. half the
    -- time. Clamped on read so a bad XML value cannot make mixing instantaneous.
    entry.agitatorCrustMix = SlurryPipeManager.clampCrustMult(
        xmlFile:getFloat(kp .. "slurryPipeSystem.agitator#crustMix", 1.0))
    -- [SPS 1.0.1.8] Opt-in: mix only while the vehicle itself is switched on (TurnOnVehicle) - for hydraulically
    -- driven mixers with no PTO (tower mixer): isPTOConnected() is true for any vehicle without a PTO interface,
    -- so without this the blades would "mix" whenever the tractor's motor runs. Default false = unchanged.
    entry.agitatorRequiresTurnedOn = xmlFile:getBool(kp .. "slurryPipeSystem.agitator#requiresTurnedOn", false)
    -- [SPS 1.0.1.8] Pump mixer (tower mixer): pumps the store its agitator tip stands in OUT through its connected
    -- coupler while switched on (TurnOnVehicle) and its valve lever is open - SPSM_Flow tickFlow / _pumpMixerEndpoints.
    -- The valve is a vehicle LEVER (a Cylindered movingTool the player moves, synced by Cylindered): the hydraulic
    -- valve counts as open while the lever is past half of #valveOpenRot (deg, X rotation). agitatorOnly vehicles get
    -- no SPS keys (init.lua root pass), so the cab SPS_TOGGLE_FLOW is not used here. tickPumpMixerValves derives
    -- state.valveOpen from the lever on EVERY peer each frame - no event needed.
    entry.pumpMixer = xmlFile:getBool(kp .. "slurryPipeSystem.pumpMixer#enabled", false)
    -- [SPS 1.0.1.8] the pump mixer gets the pump flow meter too (the conduit's is created above, before this flag exists)
    if entry.pumpMixer and entry.hudExtension == nil and vehicle.isClient and SPSConduitHUDExtension ~= nil then
        entry.hudExtension = SPSConduitHUDExtension.new(vehicle)
    end
    if entry.pumpMixer then
        local leverName = xmlFile:getString(kp .. "slurryPipeSystem.pumpMixer#valveLeverNode")
        if leverName ~= nil then
            entry.pumpMixerValveLever = SlurryNodeUtil.findVehicleNodeByName(vehicle, leverName, true)
            if entry.pumpMixerValveLever == nil then
                print(string.format("[SPS] WARNING: pumpMixer valveLeverNode '%s' not found on %s - valve stays closed",
                    tostring(leverName), tostring(vehicle.configFileName)))
            end
        end
        entry.pumpMixerValveOpenRot = math.rad(xmlFile:getFloat(kp .. "slurryPipeSystem.pumpMixer#valveOpenRot", 15))
    end
    local agitatorTipNodeName = xmlFile:getString(kp .. "slurryPipeSystem.agitator#tipNode", nil)
    if agitatorTipNodeName ~= nil then
        -- [SPS 1.0.1.8] Issue #33: accept an i3dMapping id or an index path ("0>0|4")
        -- as well as a plain node name, and search EVERY component by name — the
        -- old lookup walked component 1 only and knew nothing about i3dMappings.
        local tipName = agitatorTipNodeName:match("^%s*(.-)%s*$")
        local tipNode = nil
        local mapping = vehicle.i3dMappings ~= nil and vehicle.i3dMappings[tipName] or nil
        if mapping ~= nil then
            tipNode = type(mapping) == "table" and mapping.nodeId or nil
            if tipNode == nil and type(mapping) == "string" and vehicle.components ~= nil then
                tipNode = I3DUtil.indexToObject(vehicle.components, mapping, nil)
            end
        elseif tipName:match("^%d+[>|]") or tipName:match("^%d+$") then
            if vehicle.components ~= nil then
                tipNode = I3DUtil.indexToObject(vehicle.components, tipName, nil)
            end
        end
        if tipNode == nil or tipNode == 0 or not entityExists(tipNode) then
            tipNode = SlurryNodeUtil.findVehicleNodeByName(vehicle, tipName, true)
        end
        if tipNode ~= nil and tipNode ~= 0 then
            entry.agitatorTipNode = tipNode
            SlurryDebug.log("registerVehicle: agitator tipNode '" .. agitatorTipNodeName .. "' found for " .. tostring(vehicle.configFileName))
        else
            print(string.format("[SPS] WARNING: agitator tipNode '%s' not found on %s (name, i3dMapping id or index path) — agitator tip disabled",
                tostring(agitatorTipNodeName), tostring(vehicle.configFileName)))
        end
    end

    -- Add WATER fillType support for water intake via fill arms
    -- (SPS-registered vehicles can load water from lakes/ponds using arms)
    if vehicle.spec_fillUnit ~= nil then
        for _, fillUnit in ipairs(vehicle.spec_fillUnit.fillUnits) do
            if fillUnit.supportedFillTypes ~= nil then
                fillUnit.supportedFillTypes[FillType.WATER] = true
            end
        end
        SlurryDebug.log("registerVehicle - added WATER fillType support to " .. tostring(vehicle.configFileName))

        -- [SPS 1.0.0.9.13] Restore WATER levels that vanilla discarded during
        -- savegame load (see _saveVehicleWaterLevels). Server-side; matched by
        -- saved position + fillUnit index, applied only to a unit that came up
        -- empty. Clients receive the level via the normal fillUnit sync.
        if g_server ~= nil and self._pendingVehicleWater ~= nil
        and #self._pendingVehicleWater > 0 and vehicle.rootNode ~= nil then
            local vx, _, vz = getWorldTranslation(vehicle.rootNode)
            for i = #self._pendingVehicleWater, 1, -1 do
                local p = self._pendingVehicleWater[i]
                local dx, dz = p.x - vx, p.z - vz
                if dx*dx + dz*dz <= 1.0 then
                    local cur = vehicle:getFillUnitFillLevel(p.fui) or 0
                    if cur <= 0.001 and p.level > 0.001 then
                        local applied = vehicle:addFillUnitFillLevel(vehicle:getOwnerFarmId(), p.fui, p.level, FillType.WATER, ToolType.TRIGGER, nil)
                        SlurryPipeManager.log("registerVehicle[%s]: restored WATER %.1f l (applied %.1f) to fillUnit %d",
                            tostring(vehicle.configFileName), p.level, applied or 0, p.fui)
                    end
                    table.remove(self._pendingVehicleWater, i)
                end
            end
        end
    end

    -- A registration that carries ONLY blockage nodes (no fill arms, no couplings) is
    -- a spreader implement (e.g. the sbh4_36 dribble bar registered for its blockage
    -- nodes), NOT a slurry tanker in its own right. findAttachedDribbleBars relies on
    -- this so the controlling tanker can still discover and drive such a bar even though
    -- it is now SPS-registered.
    entry.isSpreaderImplement = (#entry.armEntries == 0)
        and (#entry.couplingEntries == 0 or entry.attachedCouplers == true)
        and (entry.blockageEntries ~= nil and #entry.blockageEntries > 0)

    -- A spreader implement (dribble bar) is registered ONLY to carry blockage nodes.
    -- It must not have a pressure system of its own: clearing entry.pressure makes
    -- updatePressure, isSpreaderDischargeActive and the HUD gauge all skip it (exactly
    -- like an openTop vessel), so it can never build phantom vacuum/pressure or fire its
    -- own spreader gating. Its controlling tanker drives everything.
    if entry.isSpreaderImplement then
        entry.pressure = nil
    end

    -- [SPS 1.0.1.6] Changeover lever: snap to the current direction at
    -- registration (fresh spawn = FILL default; a savegame restore may adjust
    -- it again in tryResolvePendingConnections, also instantly).
    self:updateDirectionAnimation(vehicle, true)
    -- [SPS 1.0.1.6] Rear valve: snap closed (spreader valve always starts closed).
    self:updateSpreaderValveAnimation(vehicle, true)
    -- [SPS 1.0.2.0] Named valve / boot / coupler-handle / control animations: known rest pose.
    self:snapOwnedAnimations(vehicle)

    -- [SPS 1.0.1.5] Custom-type safety net: a vehicle that registers as a slurry
    -- machine but whose TYPE never received the tanker override set (neither a
    -- vanilla tanker name nor a descendant of one) gets the same overrides
    -- installed on the INSTANCE here. Registration is the authority on what the
    -- vehicle is; the type families in registerOverrides are just the fast path.
    self:applyInstanceTankerOverrides(vehicle, entry)

    table.insert(self.registeredVehicles, entry)
    if entry.xmlFileOwned then xmlFile:delete() end
    SlurryDebug.log("SlurryPipeManager:registerVehicle - registered " .. tostring(vehicle.configFileName))
    self:tryResolvePendingConnections()
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.1.5] Instance-level tanker overrides — the custom-type safety net.
--
-- Case that forced this (LSFM Universal Tank Pack): a modder declares their own
-- vehicle types with vanilla-idiomatic but non-tanker parents
-- (parent="sprayer" / "tractor" / "baseFillable") and ships embedded
-- <slurryPipeSystem> blocks. The vehicles register fine — registration is
-- type-agnostic — but registerOverrides keys the tanker override set off the
-- vanilla tanker type FAMILY, so those types never receive it and the vehicle
-- behaves half-integrated (fill triggers blocked, discharge/turn-on ungated).
--
-- Fix: when a vehicle completes SLURRY registration and its type is not in
-- SlurryPipeSystemOverride.typeLevelTankerOverrides (recorded by
-- registerOverrides), wrap the same override functions directly on the vehicle
-- instance. Instance entries shadow type functions, and the wrapper reproduces
-- the (self, superFunc, ...) convention with the instance's current function as
-- superFunc — so anything the type DID install (e.g. the attached-implement
-- discharge gate, which self-guards on the attacher being registered) keeps
-- working underneath.
--
-- Deliberate boundaries, in order:
--   * Once per vehicle instance (re-registration on config change is a no-op;
--     a gsVehicleReload builds a new instance and re-applies).
--   * Never on a spreader implement (blockage-only dribble bar): its
--     controlling tanker drives it via the attached gates — wrapping the Self
--     variants on it would fight that model.
--   * Never on a vehicle that ALSO has a sprayer-side config (dual-registered
--     fert/herb machines, e.g. ux5201Super): those shipped and were tuned
--     WITHOUT the tanker set on their sprayer types; keep them byte-identical.
--     This is also what keeps the slurry and fert families unblurred — only a
--     pure slurry registration can ever gain tanker behaviour here.
--   * Only functions the instance actually has (a type without turnOnVehicle
--     has no setIsTurnedOn to wrap, etc.).
--
-- Runs wherever registerVehicle runs — server and every client — from the same
-- synced configs, so all peers converge without events. One always-on log line
-- per type per session: this is the first thing support needs to see.
-- ---------------------------------------------------------------------------
SlurryPipeManager._instanceOverrideAnnounced = {}
function SlurryPipeManager:applyInstanceTankerOverrides(vehicle, entry)
    if vehicle == nil or vehicle._spsInstanceOverridesApplied then return end
    if entry ~= nil and entry.isSpreaderImplement then return end
    -- [SPS 1.0.1.6] agitatorOnly vehicles declare themselves NOT-a-tanker (no
    -- couplers, no pump, no discharge — just a tip node); the tanker override
    -- set has nothing to gate on them. Field case: the Major agitator (typed
    -- 'mulcher') collected 2 instance overrides it never needed.
    if entry ~= nil and entry.agitatorOnly == true then return end
    if SlurryPipeSystemOverride == nil then return end
    local covered = SlurryPipeSystemOverride.typeLevelTankerOverrides
    if covered ~= nil and vehicle.typeName ~= nil and covered[vehicle.typeName] then return end
    if self:findSprayerVehicleConfigForVehicle(vehicle) ~= nil then return end

    local map = {
        getAllowLoadTriggerActivation = SlurryPipeSystemOverride.getAllowLoadTriggerActivation,
        getIsDischargeNodeActive      = SlurryPipeSystemOverride.getIsDischargeNodeActive,
        getCanToggleDischargeToGround = SlurryPipeSystemOverride.getCanToggleDischargeToGround,
        getCanToggleDischargeToObject = SlurryPipeSystemOverride.getCanToggleDischargeToObject,
        getDrawFirstFillText          = SlurryPipeSystemOverride.getDrawFirstFillText,
        setIsTurnedOn                 = SlurryPipeSystemOverride.setIsTurnedOn,
        getIsWorkAreaActive           = SlurryPipeSystemOverride.getIsWorkAreaActiveSelf,
    }
    local n = 0
    for fnName, override in pairs(map) do
        local orig = vehicle[fnName]
        if orig ~= nil and override ~= nil then
            vehicle[fnName] = function(v, ...)
                return override(v, orig, ...)
            end
            n = n + 1
        end
    end
    vehicle._spsInstanceOverridesApplied = true

    local tn = tostring(vehicle.typeName)
    if n > 0 and not SlurryPipeManager._instanceOverrideAnnounced[tn] then
        SlurryPipeManager._instanceOverrideAnnounced[tn] = true
        spsInfo(string.format(
            "[SPS] custom vehicle type '%s' is not in the tanker type family — %d tanker override(s) applied per-vehicle at registration (%s)",
            tn, n, tostring(vehicle.configFileName)))
    end
end

-- ---------------------------------------------------------------------------
-- unregisterVehicle
-- ---------------------------------------------------------------------------
function SlurryPipeManager:unregisterVehicle(vehicle)
    SlurryPipeManager.log("unregisterVehicle: enter %s", tostring(vehicle and vehicle.configFileName))
    for i, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then
            self:stopFlow(vehicle)
            -- Force-disconnect and destroy any active pipe visuals on this vehicle's couplings
            for _, coupling in ipairs(entry.couplingEntries) do
                if coupling.isConnected then
                    self:_forceDisconnect(vehicle, coupling)
                end
            end
            -- Disconnect and destroy any active pipe visuals on this vehicle's couplings
            for _, coupling in ipairs(entry.couplingEntries) do
                if coupling.isConnected then
                    self:onCouplerDisconnect(vehicle, coupling)
                end
                if coupling.pipeId ~= nil then
                    local pipeData = self.activePipes[coupling.pipeId]
                    if pipeData ~= nil and g_spsPipeVisual ~= nil then
                        g_spsPipeVisual:destroyPipe(pipeData.inst)
                        self.activePipes[coupling.pipeId] = nil
                    end
                    coupling.pipeId = nil
                end
            end
            if entry.sourceEntry ~= nil then
                for j, src in ipairs(self.sourceEntries) do
                    if src == entry.sourceEntry then table.remove(self.sourceEntries, j) break end
                end
            end
            for _, rbpEntry in ipairs(entry.rubberBootPortEntries) do
                for j, rbp in ipairs(self.rubberBootPortEntries) do
                    if rbp == rbpEntry then table.remove(self.rubberBootPortEntries, j) break end
                end
            end
            for _, ph in ipairs(entry.pipeHolderEntries or {}) do
                for _, sl in ipairs(ph.slots or {}) do                                        -- vehicle gone: pipes drop
                    if sl.pipe ~= nil and sl.pipe.spsUnstow ~= nil then sl.pipe:spsUnstow() end
                end
                for j, h in ipairs(self.pipeHolderEntries or {}) do
                    if h == ph then table.remove(self.pipeHolderEntries, j) break end
                end
            end
            for _, dh in ipairs(entry.dsHolderEntries or {}) do
                if dh.station ~= nil and dh.station.spsDsUnstow ~= nil then dh.station:spsDsUnstow() end   -- vehicle gone: the station drops
                for j, h in ipairs(self.dsHolderEntries or {}) do
                    if h == dh then table.remove(self.dsHolderEntries, j) break end
                end
            end
            if entry.pipeEffects ~= nil then
                g_effectManager:deleteEffects(entry.pipeEffects)
                entry.pipeEffects = nil
            end
            -- Per-arm embedded effects
            if entry.armEntries ~= nil then
                for _, armE in ipairs(entry.armEntries) do
                    if armE.pipeEffects ~= nil then
                        g_effectManager:deleteEffects(armE.pipeEffects)
                        armE.pipeEffects = nil
                    end
                end
            end
            -- Clean up coupling activatables
            if entry.pipeActivatables ~= nil then
                for _, activatable in ipairs(entry.pipeActivatables) do
                    activatable:delete()
                end
                entry.pipeActivatables = nil
            end
            if entry.chainActivatables ~= nil then
                for _, activatable in ipairs(entry.chainActivatables) do
                    activatable:delete()
                end
                entry.chainActivatables = nil
            end
            if entry.pumpControlActivatables ~= nil then
                for _, activatable in ipairs(entry.pumpControlActivatables) do
                    activatable:delete()
                end
                entry.pumpControlActivatables = nil
            end
            if entry.animationControlActivatables ~= nil then
                for _, activatable in ipairs(entry.animationControlActivatables) do
                    activatable:delete()
                end
                entry.animationControlActivatables = nil
            end
            if entry.outsideControlActivatables ~= nil then
                for _, activatable in ipairs(entry.outsideControlActivatables) do
                    activatable:delete()
                end
                entry.outsideControlActivatables = nil
            end
            if entry.blockageActivatables ~= nil then
                for _, activatable in ipairs(entry.blockageActivatables) do
                    activatable:delete()
                end
                entry.blockageActivatables = nil
            end
            if entry.shearBoltActivatables ~= nil then
                for _, activatable in ipairs(entry.shearBoltActivatables) do
                    activatable:delete()
                end
                entry.shearBoltActivatables = nil
            end
            if entry.engineLoopSample ~= nil then
                g_soundManager:stopSample(entry.engineLoopSample)
                g_soundManager:deleteSample(entry.engineLoopSample)
                entry.engineLoopSample = nil
            end
            if entry.vacPumpFilling ~= nil then
                g_soundManager:stopSample(entry.vacPumpFilling)
                g_soundManager:deleteSample(entry.vacPumpFilling)
                entry.vacPumpFilling = nil
            end
            if entry.vacPumpFull ~= nil then
                g_soundManager:stopSample(entry.vacPumpFull)
                g_soundManager:deleteSample(entry.vacPumpFull)
                entry.vacPumpFull = nil
            end
            if entry.gravityFlowSample ~= nil then
                g_soundManager:stopSample(entry.gravityFlowSample)
                g_soundManager:deleteSample(entry.gravityFlowSample)
                entry.gravityFlowSample = nil
            end
            if entry.hudExtension ~= nil then
                if g_currentMission ~= nil and g_currentMission.hud ~= nil then
                    g_currentMission.hud:removeInfoExtension(entry.hudExtension)
                end
                entry.hudExtension:delete()
                entry.hudExtension = nil
            end
            if entry.nodeTreeRoot ~= nil and entry.nodeTreeRoot ~= 0 then
                delete(entry.nodeTreeRoot)
                entry.nodeTreeRoot = nil
            end
            if self.cleanupGauges ~= nil then self:cleanupGauges(entry) end   -- [SPS 1.0.2.0] cloned shared gauges
            if vehicle.spec_fillTriggerVehicle ~= nil
            and vehicle.spec_fillTriggerVehicle.fillTrigger ~= nil then
                vehicle.spec_fillTriggerVehicle.fillTrigger.isEnabled = true
            end
            table.remove(self.registeredVehicles, i)
            SlurryDebug.log("unregisterVehicle - " .. tostring(vehicle.configFileName))
            return
        end
    end
end

-- ---------------------------------------------------------------------------
-- registerPlaceable
-- ---------------------------------------------------------------------------
function SlurryPipeManager:registerPlaceable(placeable)
    SlurryPipeManager.log("registerPlaceable: enter %s", tostring(placeable and placeable.configFileName))
    -- [SPS MP 1.0.0.9.2] Dedupe guard (handover item 4): a store registering twice
    -- on one machine (loadMap + finalizePlacement race / JIP re-walk) created a
    -- second coupling-table generation; store-valve/crust/disconnect lookups then
    -- resolved the stale generation and that machine kept ghost pipes. One entry
    -- per placeable, ever.
    for _, existing in ipairs(self.registeredPlaceables) do
        if existing.placeable == placeable then
            SlurryPipeManager.log("registerPlaceable: duplicate suppressed for %s", tostring(placeable and placeable.configFileName))
            return
        end
    end
    local config = self:findPlaceableConfigForPlaceable(placeable)
    if config == nil then return end

    -- Embedded vs bundled xml (see registerVehicle for rationale).
    local xmlFile
    local xmlFileOwned = false
    if config.isEmbedded then
        xmlFile = placeable.xmlFile
    else
        xmlFile = XMLFile.load("spsPlaceablePoints", config.xmlFilePath)
        xmlFileOwned = true
    end
    if xmlFile == nil then return end

    local kp = config.xmlKeyPrefix or ""

    -- [SPS 1.0.0.9.24] Per-config coupler animation definitions — see
    -- registerVehicle. Makes the <couplerAnimations> block inside a
    -- third-party placeable's own xml (as shipped in the cow shed example)
    -- actually functional.
    local localAnimLibrary = nil
    if SPSCouplerAnimator ~= nil and SPSCouplerAnimator.parseLocal ~= nil then
        localAnimLibrary = SPSCouplerAnimator.parseLocal(xmlFile, kp .. "slurryPipeSystem.")
    end

    -- Optional nodeTree: links SPS nodes onto the placeable hierarchy.
    local linkedNodes = {}
    local nodeTreePath = xmlFile:getString(kp .. "slurryPipeSystem.nodeTree#filename")
    if nodeTreePath ~= nil then
        local configFolder = config.xmlFilePath:match("^(.*[/\\])")
        local fullPath = configFolder .. nodeTreePath
        local nodeTreeRoot = loadI3DFile(fullPath)
        if nodeTreeRoot ~= nil and nodeTreeRoot ~= 0 then
            local function findByName(root, name)
                if getName(root) == name then return root end
                for i = 0, getNumOfChildren(root) - 1 do
                    local found = findByName(getChildAt(root, i), name)
                    if found ~= nil then return found end
                end
                return nil
            end
            local searchRoot = placeable.components ~= nil
                and placeable.components[1] ~= nil
                and placeable.components[1].node or nil
            local spsRoot = getChildAt(nodeTreeRoot, 0)
            if spsRoot ~= nil and spsRoot ~= 0 and searchRoot ~= nil then
                for groupIdx = 0, getNumOfChildren(spsRoot) - 1 do
                    local group = getChildAt(spsRoot, groupIdx)
                    for containerIdx = 0, getNumOfChildren(group) - 1 do
                        local container  = getChildAt(group, containerIdx)
                        local targetName = getName(container)
                        local liveParent = findByName(searchRoot, targetName)
                        if liveParent ~= nil then
                            local children = {}
                            for childIdx = 0, getNumOfChildren(container) - 1 do
                                table.insert(children, getChildAt(container, childIdx))
                            end
                            for _, spsNode in ipairs(children) do
                                removeFromPhysics(spsNode)
                                link(liveParent, spsNode)
                                addToPhysics(spsNode)
                                table.insert(linkedNodes, spsNode)
                            end
                        else
                        end
                    end
                end
            end
            delete(nodeTreeRoot)
        else
        end
    end
    -- [SPS 1.0.1.8] build-menu "Ramp: No" - drop the ramp nodes the nodeTree just linked (SPSRampConfiguration)
    if SPSRampConfiguration ~= nil then SPSRampConfiguration.apply(placeable) end

    
    -- [SPS 1.0.0.9.11] Manifest tails no longer carry the mod-folder name
    -- (players rename downloaded map folders at will), so a placeable from a
    -- DIFFERENT map with the same relative path can path-match. Verify the
    -- match by outcome: a bundled (non-embedded) config whose nodeTree linked
    -- ZERO nodes hit the wrong placeable — bail before hideNodes, couplings or
    -- state touch it. Embedded configs are self-owned and never bail here.
    if not config.isEmbedded and #linkedNodes == 0 then
        SlurryPipeManager.log("registerPlaceable: config path-matched %s but no nodeTree targets exist — wrong placeable, skipping",
            tostring(placeable.configFileName))
        if xmlFileOwned then xmlFile:delete() end
        return
    end

    local function findLinkedNode(name)
        if name == nil or name == "" then return nil end
        for _, n in ipairs(linkedNodes) do
            if getName(n) == name then return n end
        end
        -- [SPS] Embedded-i3d fallback. Two authoring styles are supported:
        --   (1) nodeTree + fillPoints.xml: SPS nodes are loaded from a separate
        --       nodeTree.i3d and linked onto the placeable, collected in linkedNodes
        --       (the loop above resolves them). This is the baseTank path.
        --   (2) own-folder placeable: the SPS nodes are baked into the placeable's
        --       OWN i3d and its own <slurryPipeSystem> xml, so no nodeTree is loaded
        --       and linkedNodes is empty. In that case resolve the requested name by
        --       searching the placeable's own component tree (same approach already
        --       used by hideNodes below). Only reached on a linkedNodes miss, so the
        --       nodeTree path (1) is unchanged.
        if placeable.components ~= nil then
            local function searchByName(node)
                if node == nil or node == 0 then return nil end
                if getName(node) == name then return node end
                for i = 0, getNumOfChildren(node) - 1 do
                    local found = searchByName(getChildAt(node, i))
                    if found ~= nil then return found end
                end
                return nil
            end
            for _, comp in ipairs(placeable.components) do
                if comp ~= nil and comp.node ~= nil and comp.node ~= 0 then
                    local hit = searchByName(comp.node)
                    if hit ~= nil then
                        SlurryDebug.log("findLinkedNode: resolved '" .. tostring(name)
                            .. "' from placeable i3d (embedded, no nodeTree)")
                        return hit
                    end
                end
            end
        end
        -- [SPS 1.0.1.4] Whitespace-tolerant last resort, mirroring the vehicle
        -- resolver: GIANTS Editor saves invisible trailing spaces in node names
        -- and every exact comparison above then fails. Only reached on a full
        -- miss; rescues the node and warns loudly so the author fixes the i3d.
        local want = name:match("^%s*(.-)%s*$")
        local function eq(nm) return nm ~= nil and nm:match("^%s*(.-)%s*$") == want end
        local found = nil
        for _, n in ipairs(linkedNodes) do
            if eq(getName(n)) then found = n break end
        end
        if found == nil and placeable.components ~= nil then
            local function searchTrimmed(node)
                if node == nil or node == 0 then return nil end
                if eq(getName(node)) then return node end
                for i = 0, getNumOfChildren(node) - 1 do
                    local f = searchTrimmed(getChildAt(node, i))
                    if f ~= nil then return f end
                end
                return nil
            end
            for _, comp in ipairs(placeable.components) do
                if comp ~= nil and comp.node ~= nil and comp.node ~= 0 then
                    found = searchTrimmed(comp.node)
                    if found ~= nil then break end
                end
            end
        end
        if found ~= nil then
            print(string.format(
                "[SPS] WARNING: node '%s' on %s only matched after trimming whitespace (actual name '%s') — fix the node name in the i3d",
                tostring(name), tostring(placeable.configFileName), tostring(getName(found))))
        end
        return found
    end

    -- Recursive search through a node tree collecting ALL nodes matching name
    local function findAllInTree(root, name, results)
        if root == nil or root == 0 then return end
        if getName(root) == name then table.insert(results, root) end
        for i = 0, getNumOfChildren(root) - 1 do
            findAllInTree(getChildAt(root, i), name, results)
        end
    end

    -- Hide named nodes from the base game i3d. Stored so visibility can be
    -- restored if the mod is removed while the placeable remains in the world.
    local hiddenNodes = {}
    local hideIndex = 0
    while true do
        local hKey = string.format(kp .. "slurryPipeSystem.hideNodes.node(%d)", hideIndex)
        if not xmlFile:hasProperty(hKey) then break end
        local nodeName = xmlFile:getString(hKey .. "#name")
        if nodeName ~= nil and nodeName ~= "" then
            local compRoot = placeable.components ~= nil
                and placeable.components[1] ~= nil
                and placeable.components[1].node or nil
            if compRoot ~= nil then
                local matches = {}
                findAllInTree(compRoot, nodeName, matches)
                if #matches > 0 then
                    -- [SPS 1.0.2.3] 2026-12-26 animated="true": the building's OWN animation keeps switching this node
                    -- on (seen on another mod's sheds: the lid animation shows the suction hose), so hiding it once does
                    -- not last. The node goes into a hidden holder put at its own place under its parent (the index
                    -- paths of its siblings stay as they were), and the SPS nodes linked onto that same parent are
                    -- shown / hidden with the node's own visibility flag (tickLidHoseMirrors) - the SPS connector
                    -- appears with the lid exactly as the building's hose would. No change to the building's model.
                    local animated = xmlFile:getBool(hKey .. "#animated", false)
                    for _, found in ipairs(matches) do
                        local parent = animated and getParent(found) or nil
                        if parent ~= nil and parent ~= 0 then
                            local index = getChildIndex(found)
                            local holder = createTransformGroup("spsHidden_" .. tostring(nodeName))
                            link(parent, holder)
                            link(holder, found)
                            link(parent, holder, index)
                            setVisibility(holder, false)
                            local targets = {}
                            for _, ln in ipairs(linkedNodes) do
                                if ln ~= nil and ln ~= 0 and entityExists(ln) and getParent(ln) == parent then targets[#targets + 1] = ln end
                            end
                            self._lidHoseMirrors = self._lidHoseMirrors or {}
                            table.insert(self._lidHoseMirrors, { placeable = placeable, source = found, holder = holder,
                                                                 parent = parent, index = index, targets = targets })
                            spsInfo(string.format("[SPS] hideNodes: '%s' held hidden on %s, %d SPS node(s) follow its animation",
                                tostring(nodeName), tostring(placeable.configFileName), #targets))
                        else
                            setVisibility(found, false)
                            table.insert(hiddenNodes, found)
                        end
                    end
                else
                end
            end
        end
        hideIndex = hideIndex + 1
    end

    -- Disable collisions on named nodes independently of visibility.
    -- Uses setCompoundChildActive(node, false) — stored for restore on unregister.
    local hiddenCollisions = {}
    local hideCollIndex = 0
    while true do
        local hKey = string.format(kp .. "slurryPipeSystem.hideCollisions.node(%d)", hideCollIndex)
        if not xmlFile:hasProperty(hKey) then break end
        local nodeName  = xmlFile:getString(hKey .. "#name")
        -- Try i3d index path first (node="0>18|0|2|0|5|1"), then fall back to name search
        local indexNode = xmlFile:getNode(hKey .. "#node", nil, placeable.components, placeable.i3dMappings)
        if indexNode ~= nil and indexNode ~= 0 then
            removeFromPhysics(indexNode)
            table.insert(hiddenCollisions, indexNode)
        elseif nodeName ~= nil and nodeName ~= "" then
            local compRoot = placeable.components ~= nil
                and placeable.components[1] ~= nil
                and placeable.components[1].node or nil
            if compRoot ~= nil then
                local matches = {}
                findAllInTree(compRoot, nodeName, matches)
                if #matches > 0 then
                    for _, found in ipairs(matches) do
                        removeFromPhysics(found)
                        table.insert(hiddenCollisions, found)
                    end
                else
                end
            end
        end
        hideCollIndex = hideCollIndex + 1
    end

    local fillPlaneNode = xmlFile:getNode(kp .. "slurryPipeSystem.fillPlane#node", nil, placeable.components, placeable.i3dMappings)
    local minY          = xmlFile:getFloat(kp .. "slurryPipeSystem.fillPlane#minY", 0)
    local maxY          = xmlFile:getFloat(kp .. "slurryPipeSystem.fillPlane#maxY", 1)
    local fillTypeName  = xmlFile:getString(kp .. "slurryPipeSystem.fillPlane#fillType", "LIQUIDMANURE")
    local fillType = g_fillTypeManager:getFillTypeIndexByName(fillTypeName) or FillType.LIQUIDMANURE

    -- Build XZ detection bounds from authored nodes in the nodeTree.
    -- round:     centreNode + edgeNode      (radius = XZ dist between them)
    -- rectangle: centreNode + corner1/2     (bounds in centreNode local space)
    -- Y of these nodes is irrelevant — only XZ is used for detection.
    local planeBounds    = nil
    local planeShape     = xmlFile:getString(kp .. "slurryPipeSystem.fillPlane#shape", nil)
    local centreNodeName = xmlFile:getString(kp .. "slurryPipeSystem.fillPlane#centreNodeName", nil)
    local centreNode     = findLinkedNode(centreNodeName)

    if planeShape == "round" then
        local edgeNode = findLinkedNode(xmlFile:getString(kp .. "slurryPipeSystem.fillPlane#edgeNodeName", nil))
        if centreNode ~= nil and edgeNode ~= nil then
            local cx, _, cz = getWorldTranslation(centreNode)
            local ex, _, ez = getWorldTranslation(edgeNode)
            local radius = math.sqrt((cx - ex) * (cx - ex) + (cz - ez) * (cz - ez))
            planeBounds = { shape = "round", centreNode = centreNode, radius = radius }
        else
        end
    elseif planeShape == "rectangle" then
        local corner1Node = findLinkedNode(xmlFile:getString(kp .. "slurryPipeSystem.fillPlane#corner1NodeName", nil))
        local corner2Node = findLinkedNode(xmlFile:getString(kp .. "slurryPipeSystem.fillPlane#corner2NodeName", nil))
        if centreNode ~= nil and corner1Node ~= nil and corner2Node ~= nil then
            local c1x, c1y, c1z = getWorldTranslation(corner1Node)
            local c2x, c2y, c2z = getWorldTranslation(corner2Node)
            local lx1, _, lz1 = worldToLocal(centreNode, c1x, c1y, c1z)
            local lx2, _, lz2 = worldToLocal(centreNode, c2x, c2y, c2z)
            planeBounds = {
                shape      = "rectangle",
                centreNode = centreNode,
                minX       = math.min(lx1, lx2),
                maxX       = math.max(lx1, lx2),
                minZ       = math.min(lz1, lz2),
                maxZ       = math.max(lz1, lz2),
            }
        else
        end
    elseif planeShape ~= nil then
    end

    -- [SPS 1.0.0.9.31] Multi-store placeables (<slurryStores>). Parsed BEFORE the
    -- legacy single <fillPlane> so store 1 can become the primary sourceEntry: every
    -- existing lookup, save path, coupler binding and HUD read then works unchanged
    -- against it, and the extra stores ride alongside in pEntry.storeSources.
    -- Returns nil when the block is absent, leaving the legacy path below untouched.
    local storeSources = nil
    if SlurryPipeManager.parseSlurryStores ~= nil then
        storeSources = self:parseSlurryStores(placeable, xmlFile, kp, findLinkedNode)
    end

    local sourceEntry = nil
    if storeSources ~= nil and #storeSources > 0 then
        sourceEntry = storeSources[1]
        SlurryDebug.log("registerPlaceable: " .. tostring(#storeSources) .. " slurryStore(s) on "
            .. tostring(placeable.configFileName) .. " — store 1 is primary")
    elseif fillPlaneNode ~= nil and (placeable.spec_silo ~= nil or placeable.spec_husbandry ~= nil or placeable.spec_siloExtension ~= nil) then
        sourceEntry = SlurryNodeUtil.buildStoragePlaneSource(placeable, fillPlaneNode, minY, maxY, fillType, planeBounds)
    elseif fillPlaneNode ~= nil and placeable.spec_productionPoint ~= nil then
        -- [SPS 1.0.0.9.31] A production point has no engine-driven fill plane: nothing
        -- in vanilla links its Storage levels to a plane node, so a plane authored via
        -- the legacy singular <fillPlane> block would sit frozen at its authored height
        -- and report a constant surface Y to arm detection. <slurryStores> exists for
        -- exactly this case (it drives the plane itself) — say so rather than silently
        -- building a broken source. Fall through to coupling-only so the couplers,
        -- which do not need a plane, keep working.
        print("[SPS WARNING] " .. tostring(placeable.configFileName)
            .. ": <fillPlane> is not supported on a production point because nothing drives"
            .. " the plane. Use <slurryStores><slurryStore .../></slurryStores> instead."
            .. " Continuing with coupling-only access.")
        local storage = nil
        if placeable.spec_productionPoint.productionPoint ~= nil
        and placeable.spec_productionPoint.productionPoint.storage ~= nil then
            storage = placeable.spec_productionPoint.productionPoint.storage
        end
        if storage ~= nil then
            sourceEntry = {
                type      = SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE,
                placeable = placeable,
                storage   = storage,
                fillPlaneNode = nil,
                minY      = 0,
                maxY      = 1,
                fillType  = fillType,
                planeBounds = nil,
                debugLabel = tostring(placeable.configFileName):match("([^/]+)%.xml$") or "placeable",
            }
        end
    elseif fillPlaneNode == nil and (placeable.spec_husbandry ~= nil or placeable.spec_productionPoint ~= nil) then
        -- No fill plane authored — husbandry/production point placeable with coupling-only access.
        -- Build a minimal sourceEntry so coupling flow can read/write the storage
        -- even though arm surface detection is not possible.
        local storage = nil
        local sh = placeable.spec_husbandry
        if sh ~= nil and sh.storage ~= nil and type(sh.storage.getFillLevel) == "function" then
            storage = sh.storage
        end
        if storage == nil and placeable.spec_productionPoint ~= nil
        and placeable.spec_productionPoint.productionPoint ~= nil
        and placeable.spec_productionPoint.productionPoint.storage ~= nil then
            storage = placeable.spec_productionPoint.productionPoint.storage
        end
        if storage ~= nil then
            sourceEntry = {
                type      = SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE,
                placeable = placeable,
                storage   = storage,
                fillPlaneNode = nil,
                minY      = 0,
                maxY      = 1,
                fillType  = fillType,
                planeBounds = nil,
                debugLabel = tostring(placeable.configFileName):match("([^/]+)%.xml$") or "placeable",
            }
            SlurryDebug.log("registerPlaceable: coupling-only sourceEntry for " .. tostring(placeable.configFileName))
        else
            SlurryDebug.log("registerPlaceable: no storage found for coupling-only placeable " .. tostring(placeable.configFileName))
        end
    end
    -- [SPS 1.0.0.9.26] Buying-station placeable (vanilla type "buyingStation",
    -- PlaceableBuyingStation/BuyingStation.lua — verified source): an infinite
    -- PAID source. No Storage object exists; the vanilla station performs the
    -- whole purchase (fill + per-litre charge + money HUD) inside
    -- addFillLevelToFillableObject, so the sourceEntry only carries the station
    -- handle plus the config-declared fillType. Pipe-only by construction: no
    -- fillPlane is authored, so fill arms can never detect or connect to it.
    if sourceEntry == nil and placeable.spec_buyingStation ~= nil
    and placeable.spec_buyingStation.buyingStation ~= nil then
        local bsFillTypeName = xmlFile:getString(kp .. "slurryPipeSystem.buyingStation#fillType", "LIQUIDMANURE")
        -- [SPS 1.0.0.9.27] Switchable sold type on ONE coupler: #fillTypes is a
        -- space-separated ordered cycle (e.g. "LIQUIDMANURE DIGESTATE") with
        -- optional #default selection. Legacy single #fillType still works
        -- (one-entry cycle = switch prompt never shows). The live selection is
        -- sourceEntry.fillType — _resolveSourceFillType and
        -- transferFillFromBuyingStation already read exactly that field, so the
        -- walk-up switch only ever mutates it (server-authoritative via
        -- SPSBuyStationEvent).
        local bsFillTypes = {}
        local bsTypesStr = xmlFile:getString(kp .. "slurryPipeSystem.buyingStation#fillTypes", nil)
        if bsTypesStr ~= nil then
            for ftName in bsTypesStr:gmatch("%S+") do
                local ftIdx = g_fillTypeManager:getFillTypeIndexByName(ftName)
                if ftIdx ~= nil then
                    table.insert(bsFillTypes, ftIdx)
                else
                    SlurryDebug.log("registerPlaceable: buyingStation#fillTypes unknown fillType '" .. tostring(ftName) .. "' ignored")
                end
            end
        end
        if #bsFillTypes == 0 then
            table.insert(bsFillTypes, g_fillTypeManager:getFillTypeIndexByName(bsFillTypeName) or FillType.LIQUIDMANURE)
        end
        local bsDefault = nil
        local bsDefaultStr = xmlFile:getString(kp .. "slurryPipeSystem.buyingStation#default", nil)
        if bsDefaultStr ~= nil then
            bsDefault = g_fillTypeManager:getFillTypeIndexByName(bsDefaultStr)
        end
        local bsSelected = bsFillTypes[1]
        if bsDefault ~= nil then
            for _, ftIdx in ipairs(bsFillTypes) do
                if ftIdx == bsDefault then bsSelected = bsDefault break end
            end
        end
        -- [SPS 1.0.0.9.28] SPS-extra sold types: fillTypes the vanilla station
        -- does NOT declare (e.g. WATER on a slurry well). The vanilla purchase
        -- path would crash on them (getEffectiveFillTypePrice indexes
        -- fillTypePricesScale, nil for undeclared types — verified source), so
        -- transferFillFromBuyingStation performs the SPS-side purchase for
        -- these with the same price maths, at the per-type #priceScale below
        -- (0 = free). Declared as child elements:
        --   <extraFillType name="WATER" priceScale="0.1"/>
        -- Extra types are appended to the switch cycle after #fillTypes.
        local bsExtraScales = {}
        local extraIdx = 0
        while true do
            local eKey = string.format(kp .. "slurryPipeSystem.buyingStation.extraFillType(%d)", extraIdx)
            if not xmlFile:hasProperty(eKey) then break end
            local eName = xmlFile:getString(eKey .. "#name", nil)
            local eIdx  = eName ~= nil and g_fillTypeManager:getFillTypeIndexByName(eName) or nil
            if eIdx ~= nil then
                local already = false
                for _, ftIdx in ipairs(bsFillTypes) do
                    if ftIdx == eIdx then already = true break end
                end
                if not already then
                    table.insert(bsFillTypes, eIdx)
                end
                bsExtraScales[eIdx] = xmlFile:getFloat(eKey .. "#priceScale", 1.0)
            else
                SlurryDebug.log("registerPlaceable: buyingStation.extraFillType unknown fillType '" .. tostring(eName) .. "' ignored")
            end
            extraIdx = extraIdx + 1
        end
        -- [SPS 1.0.2.0] BUY + SELL POINT: <buyingStation sellPriceScale="0.5" sellFillTypes="LIQUIDMANURE DIGESTATE">
        -- makes the station also BUY the farm's slurry through a coupler with flowDirection="BOTH" / "DISCHARGE":
        -- the farm is paid pricePerLiter x sellPriceScale x economy multiplier per litre (SPSM_Flow addToSource).
        -- sellFillTypes defaults to every type of the switch cycle; absent sellPriceScale = FILL-only as before.
        local bsSellScales = nil
        local bsSellScale = xmlFile:getFloat(kp .. "slurryPipeSystem.buyingStation#sellPriceScale", nil)
        if bsSellScale ~= nil and bsSellScale > 0 then
            bsSellScales = {}
            local sellTypesStr = xmlFile:getString(kp .. "slurryPipeSystem.buyingStation#sellFillTypes", nil)
            if sellTypesStr ~= nil then
                for ftName in sellTypesStr:gmatch("%S+") do
                    local ftIdx = g_fillTypeManager:getFillTypeIndexByName(ftName)
                    if ftIdx ~= nil then bsSellScales[ftIdx] = bsSellScale
                    else SlurryDebug.log("registerPlaceable: buyingStation#sellFillTypes unknown fillType '" .. tostring(ftName) .. "' ignored") end
                end
            else
                for _, ftIdx in ipairs(bsFillTypes) do bsSellScales[ftIdx] = bsSellScale end
            end
        end
        sourceEntry = {
            type       = SPS_SOURCE_TYPE_BUYING_STATION,
            placeable  = placeable,
            station    = placeable.spec_buyingStation.buyingStation,
            fillType   = bsSelected,
            fillTypes  = bsFillTypes,
            sellScales = bsSellScales,   -- [SPS 1.0.2.0] fillType -> sell price scale (nil = fill-only station)
            -- [SPS 1.0.0.9.28] fillType -> priceScale for SPS-extra sold types
            -- (empty when only vanilla-declared types are sold).
            extraPriceScales = bsExtraScales,
            -- Optional authored consistency for bought slurry. nil = no blend
            -- applied on fill (tank average unchanged) — see
            -- transferFillFromBuyingStation.
            thickness  = xmlFile:getFloat(kp .. "slurryPipeSystem.buyingStation#thickness", nil),
            crust      = xmlFile:getFloat(kp .. "slurryPipeSystem.buyingStation#crust", nil),
            debugLabel = tostring(placeable.configFileName):match("([^/]+)%.xml$") or "buyingStation",
            -- [SPS 1.0.1.8] Optional fill-arm access. A buying station has no Storage
            -- and no engine-driven plane, so the authored <fillPlane> node is read as a
            -- STATIC surface (its world Y as placed) and the <fillPlane> shape bounds
            -- give the XZ footprint the arm centre must be inside. Both nil = pipe only,
            -- exactly the pre-1.0.1.8 behaviour. The draw itself still goes through
            -- transferFillFromBuyingStation, so the arm pays per litre like a coupler.
            fillPlaneNode = (fillPlaneNode ~= nil and planeBounds ~= nil) and fillPlaneNode or nil,
            planeBounds   = (fillPlaneNode ~= nil and planeBounds ~= nil) and planeBounds or nil,
        }
        if fillPlaneNode ~= nil and planeBounds == nil then
            print("[SPS WARNING] " .. tostring(placeable.configFileName)
                .. ": buying station <fillPlane> has no shape bounds (shape/centreNodeName/edge or corner nodes)"
                .. " - fill arms cannot detect it; pipe access only")
        end
        SlurryDebug.log("registerPlaceable: buying-station sourceEntry for " .. tostring(placeable.configFileName)
            .. " (types=" .. tostring(#bsFillTypes) .. ", armPlane=" .. tostring(sourceEntry.planeBounds ~= nil) .. ")")
    end
    if sourceEntry ~= nil then
        table.insert(self.sourceEntries, sourceEntry)
    end
    -- [SPS 1.0.0.9.31] Stores 2..n are real sources too — an arm dipped in the second
    -- lagoon resolves through self.sourceEntries like any other. Store 1 is already in
    -- (it IS sourceEntry), so start at 2 and never double-insert it.
    if storeSources ~= nil then
        for i = 2, #storeSources do
            table.insert(self.sourceEntries, storeSources[i])
        end
    end

    -- [SPS 1.0.0.9.31] Couplers are built before pEntry exists, but store binding
    -- needs the same lookup pEntry would provide. A stub carrying just the two fields
    -- getStoreSources reads keeps that lookup on one code path instead of two.
    local pEntryStub = { storeSources = storeSources, sourceEntry = sourceEntry }

    -- Pipe couplings: mountNodeName (nodeTree) or node+offset (i3dMapping legacy)
    local storeCouplings = {}
    local couplingIndex  = 0

    -- Helper used in per-coupling effect building below
    local function findChildByName(parent, name)
        for i = 0, getNumOfChildren(parent) - 1 do
            local child = getChildAt(parent, i)
            if getName(child) == name then return child end
            local found = findChildByName(child, name)
            if found ~= nil then return found end
        end
    end

    while true do
        local cKey = string.format(kp .. "slurryPipeSystem.pipeCouplings.pipeCoupling(%d)", couplingIndex)
        if not xmlFile:hasProperty(cKey) then break end
        local couplingId    = xmlFile:getInt(cKey .. "#id", couplingIndex + 1)
        local mountNodeName = xmlFile:getString(cKey .. "#mountNodeName")
        local mountNode, arcNode

        if mountNodeName ~= nil then
            mountNode = findLinkedNode(mountNodeName)
            arcNode   = nil
            if mountNode == nil then
                couplingIndex = couplingIndex + 1
                continue
            end
        else
            local parentNodeId = xmlFile:getNode(cKey .. "#node", nil, placeable.components, placeable.i3dMappings)
            if parentNodeId ~= nil then
                local ox = xmlFile:getFloat(cKey .. "#offsetX", 0)
                local oy = xmlFile:getFloat(cKey .. "#offsetY", 0)
                local oz = xmlFile:getFloat(cKey .. "#offsetZ", 0)
                if ox ~= 0 or oy ~= 0 or oz ~= 0 then
                    mountNode = SlurryNodeUtil.injectTransformNode(parentNodeId, ox, oy, oz, "sps_store_coupling" .. tostring(couplingId))
                else
                    mountNode = parentNodeId
                end
                arcNode = parentNodeId
            end
        end

        if mountNode ~= nil then
            local deployable = xmlFile:getBool(cKey .. "#deployable", false)

            -- undeployedVisibleNodes: space-separated list of node names.
            -- Searches deep through all linked node subtrees (not just direct links).
            local function findDeepLinkedNode(name)
                if name == nil or name == "" then return nil end
                for _, root in ipairs(linkedNodes) do
                    local function deepSearch(n)
                        if n == nil or n == 0 then return nil end
                        if getName(n) == name then return n end
                        for i = 0, getNumOfChildren(n) - 1 do
                            local found = deepSearch(getChildAt(n, i))
                            if found ~= nil then return found end
                        end
                        return nil
                    end
                    local found = deepSearch(root)
                    if found ~= nil then return found end
                end
                return nil
            end

            local undeployedVisibleNodes = {}
            local undeployedStr = xmlFile:getString(cKey .. "#undeployedVisibleNode", nil)
            if undeployedStr ~= nil then
                for nodeName in undeployedStr:gmatch("%S+") do
                    local n = findDeepLinkedNode(nodeName)
                    if n ~= nil then
                        table.insert(undeployedVisibleNodes, n)
                    else
                    end
                end
            end

            local sc = {
                id                       = couplingId,
                mountNode                = mountNode,
                arcNode                  = arcNode,
                inNode                   = nil,
                outNode                  = nil,
                valveType                = xmlFile:getString(cKey .. "#valveType", SPS_VALVE_TYPE_MANUAL),
                flowDirection            = xmlFile:getString(cKey .. "#flowDirection", "BOTH"),
                connectorType            = xmlFile:getString(cKey .. "#connector", "female"),
                connectorAnimationId     = xmlFile:getInt(cKey .. "#connectorAnimation"),
                valveAnimationId         = xmlFile:getInt(cKey .. "#valveAnimation"),
                isConnected              = false,
                valveOpen                = false,
                connectedTarget          = nil,
                connectedPartnerCoupling = nil,
                pipeId                   = nil,
                -- [SPS 1.0.0.9.31] #storeId binds this coupler to one declared
                -- <slurryStore>, so a draw through it moves that lagoon's level and
                -- therefore that lagoon's plane. Omitted (or no stores declared) keeps
                -- the legacy behaviour of pointing at the placeable's primary source;
                -- the existing per-coupler #fillType restriction still applies on top,
                -- which is what lets a second coupler serve DIGESTATE off the same
                -- Storage with no store of its own.
                sourceEntry              = (function()
                    if storeSources == nil then return sourceEntry end
                    local declaredStoreId = xmlFile:getInt(cKey .. "#storeId", nil)
                    local declaredFtName  = xmlFile:getString(cKey .. "#fillType", nil)
                    local declaredFt      = declaredFtName ~= nil
                        and g_fillTypeManager:getFillTypeIndexByName(declaredFtName) or nil
                    return self:getStoreSourceForCoupling(pEntryStub, declaredStoreId, declaredFt)
                end)(),
                -- [SPS] Per-coupler fillType restriction (e.g. BGA500's separate
                -- LIQUIDMANURE / DIGESTATE couplers on one shared storage). nil = no
                -- restriction declared in XML = unchanged legacy behaviour.
                fillType                 = (function()
                    local ftName = xmlFile:getString(cKey .. "#fillType")
                    if ftName == nil then return nil end
                    return g_fillTypeManager:getFillTypeIndexByName(ftName)
                end)(),
                placeable                = placeable,
                deployable               = deployable,
                isDeployed               = not deployable,
                pipeEffects              = nil,
                inletDistance            = 1.5,
                effectPlaying            = false,
                undeployedVisibleNodes   = undeployedVisibleNodes,
                -- [SPS 1.0.0.9.25] Optional hydraulic head node for this store
                -- coupler: the highest point of the internal pipe run (e.g. a
                -- slurry tower's fill riser crest). REQUIRED for this coupler to
                -- take part in vehicle<->store head equalisation — a store
                -- coupler without it is ignored by equalisation exactly as all
                -- store couplers were before (pumped flow unaffected). Gravity
                -- flow through this coupler, in EITHER direction, only runs
                -- while the driving surface is above this node.
                headHeightNode           = findDeepLinkedNode(xmlFile:getString(cKey .. "#headHeightNodeName", nil)),
                -- [SPS 1.0.0.9.29] Optional lid link: saveId of a vanilla
                -- AnimatedObject on THIS placeable (modder's own <animatedObjects>
                -- section). When declared, SPS drives that object open on deploy /
                -- closed on undeploy (vanilla AnimatedObject self-syncs in MP), the
                -- coupler only connects while the lid is fully open, and the lid's
                -- walk-up trigger is locked while any linked coupler is deployed or
                -- connected. Absent = unchanged legacy deploy behaviour.
                deployAnimObjectSaveId   = xmlFile:getString(cKey .. "#deployAnimatedObjectSaveId", nil),
                deployAnimObject         = nil,   -- resolved lazily by SPSM_Couplers:getCouplingLidObject
                deployAnimObjectMissing  = false, -- warn-once latch when saveId doesn't resolve
            }
            -- Find inNode and outNode children of the mountNode
            for i = 0, getNumOfChildren(mountNode) - 1 do
                local child = getChildAt(mountNode, i)
                local childName = getName(child)
                if childName == "inNode" then
                    sc.inNode = child
                elseif childName == "outNode" then
                    sc.outNode = child
                end
            end
            -- Bind coupler animations if either id is declared on this coupling.
            if SPSCouplerAnimator ~= nil
            and (sc.connectorAnimationId ~= nil or sc.valveAnimationId ~= nil) then
                SPSCouplerAnimator.ensureLoaded(self.modDirectory)
                if sc.connectorAnimationId ~= nil then
                    sc.connectorAnim = SPSCouplerAnimator.bind(sc.mountNode, sc.connectorAnimationId, localAnimLibrary)
                end
                if sc.valveAnimationId ~= nil then
                    sc.valveAnim = SPSCouplerAnimator.bind(sc.mountNode, sc.valveAnimationId, localAnimLibrary)
                end
                SlurryPipeManager.log("sprayer bind DIAG (sc): id=%s connIds=%s/%s bound=%s/%s",
                    tostring(sc.id), tostring(sc.connectorAnimationId), tostring(sc.valveAnimationId),
                    tostring(sc.connectorAnim ~= nil), tostring(sc.valveAnim ~= nil))
            end
            -- Deployable couplings start hidden; undeployedVisibleNodes start visible
            if deployable then
                setVisibility(sc.mountNode, false)
                removeFromPhysics(sc.mountNode)
                for _, n in ipairs(undeployedVisibleNodes) do
                    setVisibility(n, true)
                end
            end

            -- Build inlet pipe effects for this coupling if declared.
            -- [SPS 1.0.0.10.5] Smoke is OPTIONAL: only effectNode(0) is required;
            -- effectNode(1) (smoke) may be absent or unresolvable and the stream
            -- still builds. Timing/shaping attributes read from the <effects>
            -- block (defaults = previous hardcoded values).
            local effectNodeName = xmlFile:getString(cKey .. ".effects.effectNode(0)#effectNode")
            local smokeNodeName  = xmlFile:getString(cKey .. ".effects.effectNode(1)#effectNode")
            sc.inletDistance     = xmlFile:getFloat(cKey .. ".effects#inletDistance", 1.5)
            if g_client ~= nil and effectNodeName ~= nil then
                local effectNode = findLinkedNode(effectNodeName)
                if effectNode ~= nil then
                    local smokeNode = nil
                    if smokeNodeName ~= nil then
                        smokeNode = findChildByName(effectNode, smokeNodeName)
                    end
                    local ep = SlurryPipeManager.readEffectParams(xmlFile, cKey .. ".effects")
                    do
                        if g_effectManager:getEffectClass("PipeEffect") == nil and PipeEffect ~= nil then
                            g_effectManager:registerEffectClass("PipeEffect", PipeEffect)
                        end
                        if g_effectManager:getEffectClass("ShaderPlaneEffect") == nil and ShaderPlaneEffect ~= nil then
                            g_effectManager:registerEffectClass("ShaderPlaneEffect", ShaderPlaneEffect)
                        end
                        local effects = {}
                        local pe = PipeEffect.new()
                        pe.parent             = placeable
                        pe.baseDirectory      = placeable.baseDirectory or ""
                        pe.rootNodes          = effectNode
                        pe.node               = getChildAt(effectNode, 0)
                        pe.maxBending         = ep.stream.maxBending
                        pe.extraDistance      = ep.stream.extraDistance
                        pe.updateDistance     = true
                        pe.distance           = 0
                        pe.controlPointY      = 0
                        pe.worldTarget        = { 0, 0, 0 }
                        pe.controlPoint       = { 10, 0.25, 0, 0 }
                        pe.shapeScaleSpread   = { 0.6, 1, 1, 0 }
                        pe.uvScaleSpeedFreqAmp = nil
                        -- nil when no smoke node: PipeEffect:update nil-guards this field
                        pe.positionUpdateNodes = smokeNode ~= nil and { smokeNode } or nil
                        pe.materialType       = "spsSlurryPipe"
                        pe.materialTypeId     = 1
                        pe.dynamicFillType    = false
                        pe.hasValidMaterial   = false
                        pe.lastFillTypeIndex  = nil
                        pe.fadeInTime         = ep.stream.fadeInTime
                        pe.fadeOutTime        = ep.stream.fadeOutTime
                        pe.startDelay         = ep.stream.startDelay
                        pe.stopDelay          = ep.stream.stopDelay
                        pe.currentDelay       = ep.stream.startDelay
                        pe.state              = ShaderPlaneEffect.STATE_OFF
                        pe.planeFadeTime      = ep.stream.planeFadeTime
                        pe.fadeCur            = { -1, 1 }
                        pe.fadeDir            = { 1, 1 }
                        pe.fadeX              = { -1, 1 }
                        pe.fadeY              = { -1, 1 }
                        pe.alwaysVisibile     = false
                        pe.showOnFirstUse     = false
                        pe.prio               = 0
                        pe.deleteListeners    = {}
                        pe.startRestriction   = {}
                        pe.allowUpdate        = true
                        pe.lastUpdateTime     = 0
                        setVisibility(pe.node, false)
                        g_effectManager:setUpdateDistance({ pe }, math.huge)
                        if g_spsSlurryMaterial ~= nil then
                            setMaterial(pe.node, g_spsSlurryMaterial, 0)
                            pe.hasValidMaterial = true
                            pe.useBaseMaterial  = true
                        end
                        table.insert(effects, pe)
                        -- Smoke layer — OPTIONAL, only built when a smoke node
                        -- resolved. The stream works alone without it.
                        if smokeNode ~= nil then
                            local se = ShaderPlaneEffect.new()
                            se.parent             = placeable
                            se.baseDirectory      = placeable.baseDirectory or ""
                            se.rootNodes          = smokeNode
                            se.node               = smokeNode
                            se.materialType       = "unloadingSmoke"
                            se.materialTypeId     = 1
                            se.dynamicFillType    = false
                            se.hasValidMaterial   = false
                            se.lastFillTypeIndex  = nil
                            se.fadeInTime         = ep.smoke.fadeInTime
                            se.fadeOutTime        = ep.smoke.fadeOutTime
                            se.startDelay         = ep.smoke.startDelay
                            se.stopDelay          = ep.smoke.stopDelay
                            se.currentDelay       = ep.smoke.startDelay
                            se.state              = ShaderPlaneEffect.STATE_OFF
                            se.planeFadeTime      = ep.smoke.planeFadeTime
                            se.fadeCur            = { -1, 1 }
                            se.fadeDir            = { 1, 1 }
                            se.fadeX              = { -1, 1 }
                            se.fadeY              = { -1, 1 }
                            se.alignToWorldY      = ep.smoke.alignToWorldY
                            se.alignXAxisToWorldY = false
                            se.alwaysVisibile     = false
                            se.showOnFirstUse     = false
                            se.prio               = 0
                            se.deleteListeners    = {}
                            se.startRestriction   = {}
                            se.allowUpdate        = true
                            se.lastUpdateTime     = 0
                            setVisibility(smokeNode, false)
                            g_effectManager:setUpdateDistance({ se }, math.huge)
                            table.insert(effects, se)
                        end
                        sc.pipeEffects = effects
                    end
                end
            end

            table.insert(storeCouplings, sc)
            local activatable = SPSPipeActivatable.new(nil, sc)
            sc.activatable = activatable
            SlurryPipeManager.gateAdd(activatable)
            local chainAct = SPSChainActivatable.new(nil, 0, sc)
            sc.chainActivatable = chainAct
            SlurryPipeManager.gateAdd(chainAct)
        end
        couplingIndex = couplingIndex + 1
    end

    local pEntry = {
        placeable        = placeable,
        config           = config,
        sourceEntry      = sourceEntry,
        -- [SPS 1.0.0.9.31] Full store list for a <slurryStores> placeable; nil for
        -- every legacy one. getStoreSources(pEntry) hides the difference from callers.
        storeSources     = storeSources,
        storeCouplings   = storeCouplings,
        linkedNodes      = linkedNodes,
        hiddenNodes      = hiddenNodes,
        hiddenCollisions = hiddenCollisions,
        -- [SPS 1.0.1.8] <physicalModeHide>: parts hidden while physical pipes are in use (SPSM_PhysPipes)
        physModeHide     = self:readPhysModeHide(xmlFile, kp, placeable.components, placeable.configFileName, placeable),
        agitatorEnabled  = xmlFile:getBool(kp .. "slurryPipeSystem#agitator", false),
        -- [SPS CRUST v1.0.0.10.2] Per-store crusting speed. 1.0 = baseline
        -- (CRUST_GROW_HOURS from clean to fully crusted); 0.5 = a covered tank that
        -- crusts at half rate, 1.5 = an exposed open lagoon. Clamped on read.
        crustGrowMult    = SlurryPipeManager.clampCrustMult(
                               xmlFile:getFloat(kp .. "slurryPipeSystem#crustGrow", 1.0)),
        crustConfig      = SPSCrustVegetation ~= nil and SPSCrustVegetation.readConfig(xmlFile, kp) or nil,
        crustInstances   = nil,
        pipeAnimNode     = xmlFile:getNode(kp .. "slurryPipeSystem.pipeAnimNode#node", nil, placeable.components, placeable.i3dMappings),
        pipeAnimRX       = math.rad(xmlFile:getFloat(kp .. "slurryPipeSystem.pipeAnimNode#rx", 0)),
        pipeAnimRY       = math.rad(xmlFile:getFloat(kp .. "slurryPipeSystem.pipeAnimNode#ry", 0)),
        pipeAnimRZ       = math.rad(xmlFile:getFloat(kp .. "slurryPipeSystem.pipeAnimNode#rz", 0)),
        config           = config,
        xmlFileOwned     = xmlFileOwned,
    }
    table.insert(self.registeredPlaceables, pEntry)
    self:applyPhysModeHide(pEntry.physModeHide)

    -- Fixed (placeable) PTO agitator: parse <fixedAgitator>, resolve its nodes
    -- off the same linkedNodes, install the vehicle-detection trigger, and add
    -- the walk-up connect/disconnect activatable. Must run before xmlFile:delete.
    if SPSFixedAgitator ~= nil then
        SPSFixedAgitator.initForPlaceable(self, pEntry, xmlFile, kp, linkedNodes)
        if pEntry.fixedAgitator ~= nil and SPSFixedAgitatorActivatable ~= nil
        and g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
            local fixedAgitatorAct = SPSFixedAgitatorActivatable.new(pEntry)
            pEntry.fixedAgitatorActivatable = fixedAgitatorAct
            SlurryPipeManager.gateAdd(fixedAgitatorAct)
        end
    end

    -- [SPS 1.0.0.9.27] Buying-station type switch: walk-up activatable on the
    -- config-declared switch node (the panel by the electrical box), cycling
    -- the sold fillType. Only meaningful when more than one type is declared —
    -- getIsActivatable hides itself for single-type stations. Must run before
    -- xmlFile:delete (reads switchNodeName / switchRadius).
    if sourceEntry ~= nil and sourceEntry.type == SPS_SOURCE_TYPE_BUYING_STATION
    and SPSBuyStationActivatable ~= nil
    and g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        local switchNode = findLinkedNode(xmlFile:getString(kp .. "slurryPipeSystem.buyingStation#switchNodeName", nil))
        local switchRadius = xmlFile:getFloat(kp .. "slurryPipeSystem.buyingStation#switchRadius", 3.0)
        local buyAct = SPSBuyStationActivatable.new(pEntry, switchNode, switchRadius)
        pEntry.buyStationActivatable = buyAct
        SlurryPipeManager.gateAdd(buyAct)
    end

    if xmlFileOwned then xmlFile:delete() end
    SlurryDebug.log("registerPlaceable - registered " .. tostring(placeable.configFileName))

    -- Mark whether this store participates in the thickness model, then restore its
    -- saved two-pool state if available (migrating old single-thickness saves).
    if sourceEntry ~= nil and sourceEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        -- [SPS 1.0.0.9.31] A <slurryStore> declares its own #agitator, already applied
        -- in parseSlurryStores — a slurry lagoon crusts while a digestate lagoon beside
        -- it need not. Only fall back to the placeable-level flag when no store set it.
        if storeSources == nil then
            sourceEntry.thickeningEnabled = pEntry.agitatorEnabled == true
        end
    end
    -- [SPS 1.0.0.9.31] Restore per store. A saved entry matches when the placeable
    -- position is within a metre AND the store ids agree; a legacy entry (#storeId
    -- absent, read as 0) matches the primary store only, so old saves land exactly
    -- where they used to. Each entry is consumed once, so two lagoons at one position
    -- cannot both claim the same pool.
    if self._pendingThickness ~= nil then
        local compNode = placeable.components ~= nil and placeable.components[1] ~= nil
            and placeable.components[1].node or nil
        if compNode ~= nil then
            local px, py, pz = getWorldTranslation(compNode)
            local allStores  = (storeSources ~= nil and #storeSources > 0)
                and storeSources
                or (sourceEntry ~= nil and { sourceEntry } or {})
            for storeIdx, se in ipairs(allStores) do
                for i, pt in ipairs(self._pendingThickness) do
                    local dx, dy, dz = px - pt.px, py - pt.py, pz - pt.pz
                    local savedId = pt.storeId or 0
                    local wantId  = se.storeId or 0
                    local idMatch = (savedId == wantId)
                        or (savedId == 0 and storeIdx == 1)
                    if (dx*dx + dy*dy + dz*dz) <= 1.0 and idMatch then
                        se.thicknessDayCount = pt.dayCount
                        if pt.hasPools then
                            se.solids = pt.solids
                            se.settle = pt.settle
                            -- [SPS 1.0.0.10.4] A pool saved by a pre-fix build carries
                            -- every litre of dry matter the store has EVER held, because
                            -- pumping removed volume but no solids. Flag it for a one-shot
                            -- repair on the first server update (where the storage fill
                            -- level is guaranteed live); the value is not touched here so
                            -- registration order can never matter. Legacy #thickness saves
                            -- below never had a solids pool at all and lazy-init at
                            -- DM_FRESH, so they need no repair.
                            local loadedVer = self._loadedPoolModelVersion
                                or SlurryPipeManager.POOL_MODEL_VERSION
                            if loadedVer < SlurryPipeManager.POOL_MODEL_VERSION then
                                se._spsSolidsMigrate = true
                            end
                        else
                            -- Old #thickness gauge: treat it as settling (mixable) and let
                            -- solids lazy-init at fresh DM.
                            se._migratedSettle = pt.thickness
                        end
                        table.remove(self._pendingThickness, i)
                        SlurryDebug.log("[SPS Thickness] restored store pools for "
                            .. tostring(placeable.configFileName)
                            .. " store " .. tostring(wantId))
                        break
                    end
                end
            end
        end
    end

    self:tryResolvePendingConnections()

    -- [SPS Crust] Restore the crust-plane rise + foliage anchor, and make it work for
    -- own-folder placeables as well as nodeTree ones.
    --
    -- How baseTank works: the nodeTree linker re-parents the crust mesh (crust_fillPlane)
    -- onto the live, engine-driven slurry plane (slurryPit_fillPlane). Because it becomes
    -- a CHILD of that engine plane it tracks the slurry surface for free, and the mod only
    -- drives its local Y = settle * maxRise so it rises as the crust forms. Foliage then
    -- attaches to the crustFoliage anchor (a child of crust_fillPlane) and rides with it.
    --
    -- Own-folder placeables bake these nodes into their OWN i3d under crustPlane, so
    -- crust_fillPlane is NOT a child of the engine plane after load. We resolve it from
    -- the placeable's own tree (findLinkedNode already falls back to that) and re-parent
    -- it onto fillPlaneNode here, replicating exactly what the linker does. On baseTank it
    -- is already parented there, so the re-parent is guarded and skipped. Additive.
    if pEntry.crustConfig ~= nil and sourceEntry ~= nil
    and fillPlaneNode ~= nil and fillPlaneNode ~= 0 then
        local cc = pEntry.crustConfig
        if cc.planeNode ~= nil and cc.planeNode ~= "" then
            local crustPlaneNode = findLinkedNode(cc.planeNode)
            if crustPlaneNode ~= nil and crustPlaneNode ~= 0 then
                -- Track the engine plane by parenting onto it, unless already a child of it.
                if getParent(crustPlaneNode) ~= fillPlaneNode then
                    link(fillPlaneNode, crustPlaneNode)
                    setRotation(crustPlaneNode, 0, 0, 0)
                    SlurryDebug.log("[SPS Crust] re-parented crust plane '" .. tostring(cc.planeNode)
                        .. "' onto engine fill plane (own-folder placeable)")
                end
                sourceEntry.crustPlaneNode = crustPlaneNode; sourceEntry._crustPlaneY = nil
                sourceEntry.crustMaxRise   = cc.maxRise or 0.1
                -- Snap to the restored crust height immediately so it is correct on load.
                local settle0 = sourceEntry.settle or sourceEntry._migratedSettle or 0
                setTranslation(crustPlaneNode, 0, settle0 * sourceEntry.crustMaxRise, 0)
                SlurryDebug.log("[SPS Crust] crustPlane '" .. tostring(cc.planeNode)
                    .. "' resolved=" .. tostring(crustPlaneNode)
                    .. " maxRise=" .. tostring(sourceEntry.crustMaxRise)
                    .. " settle0=" .. tostring(settle0))
            else
                SlurryDebug.log("[SPS Crust] crustPlane '" .. tostring(cc.planeNode) .. "' NOT resolved")
            end
        end
        -- Foliage anchor: when authored, SPSCrustVegetation attaches plants here (a child
        -- of crust_fillPlane) so they ride the crust; otherwise it falls back to the plane.
        if cc.foliageNode ~= nil and cc.foliageNode ~= "" then
            local foliageAnchor = findLinkedNode(cc.foliageNode)
            if foliageAnchor ~= nil and foliageAnchor ~= 0 then
                sourceEntry.crustFoliageNode = foliageAnchor
                SlurryDebug.log("[SPS Crust] crustFoliage '" .. tostring(cc.foliageNode)
                    .. "' resolved=" .. tostring(foliageAnchor))
            else
                SlurryDebug.log("[SPS Crust] crustFoliage '" .. tostring(cc.foliageNode) .. "' NOT resolved")
            end
        end
    end

    -- Scatter crust vegetation on the fill plane if configured.
    -- [SPS 1.0.0.9.31] Multi-store placeables do this per store instead — each lagoon
    -- parents its own crust mesh, binds its own foliage anchor and holds its own plant
    -- instances — so the single-plane path below is skipped when stores are present.
    if storeSources ~= nil then
        self:initStoreCrust(pEntry)
    elseif pEntry.crustConfig ~= nil and SPSCrustVegetation ~= nil then
        SPSCrustVegetation.initForPlaceable(pEntry, self.modDirectory)
    end
end

-- ---------------------------------------------------------------------------
-- unregisterPlaceable
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- [SPS 1.0.0.9.13] Vehicle WATER level persistence.
-- SPS grants WATER support to registered tankers AFTER vehicle load (the
-- Vehicle:onFinishedLoading hook), but vanilla FillUnit applies its savegame
-- values BEFORE that point — so on reload a WATER-filled tanker restores
-- against a unit that does not yet support WATER and vanilla discards the
-- level (field report: water-filled tankers empty after save/reload; slurry
-- survives because it is natively supported). Until the seeding can run
-- pre-restore, SPS persists WATER levels itself: written at save, restored
-- at registerVehicle (position + fillUnit keyed, server-side; clients get the
-- level through the normal fillUnit sync).
-- ---------------------------------------------------------------------------
function SlurryPipeManager:_saveVehicleWaterLevels(xmlFile)
    local idx = 0
    for _, entry in ipairs(self.registeredVehicles) do
        local vehicle = entry.vehicle
        if vehicle ~= nil and vehicle.spec_fillUnit ~= nil and vehicle.rootNode ~= nil then
            for fui, fillUnit in ipairs(vehicle.spec_fillUnit.fillUnits) do
                local lvl = vehicle:getFillUnitFillLevel(fui) or 0
                if lvl > 0.001 and vehicle:getFillUnitFillType(fui) == FillType.WATER then
                    local vx, vy, vz = getWorldTranslation(vehicle.rootNode)
                    local base = string.format("slurryPipeSystem.vehicleWater.unit(%d)", idx)
                    xmlFile:setFloat(base .. "#x", vx)
                    xmlFile:setFloat(base .. "#y", vy)
                    xmlFile:setFloat(base .. "#z", vz)
                    xmlFile:setInt(base .. "#fillUnitIndex", fui)
                    xmlFile:setFloat(base .. "#level", lvl)
                    idx = idx + 1
                end
            end
        end
    end
    if idx > 0 then
        SlurryPipeManager.log("saveCouplingConnections: wrote %d vehicle WATER level(s)", idx)
    end
end

function SlurryPipeManager:_loadVehicleWaterLevels(xmlFile)
    self._pendingVehicleWater = {}
    local idx = 0
    while true do
        local base = string.format("slurryPipeSystem.vehicleWater.unit(%d)", idx)
        if not xmlFile:hasProperty(base) then break end
        table.insert(self._pendingVehicleWater, {
            x   = xmlFile:getFloat(base .. "#x", 0),
            z   = xmlFile:getFloat(base .. "#z", 0),
            fui = xmlFile:getInt(base .. "#fillUnitIndex", 1),
            level = xmlFile:getFloat(base .. "#level", 0),
        })
        idx = idx + 1
    end
    if idx > 0 then
        SlurryPipeManager.log("loadCouplingConnections: %d pending vehicle WATER level(s)", idx)
    end
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.0.9.3] Placeable detach-handler registry.
-- When a registered placeable of ANY style (store, pen, sprayer placeable, and
-- any future placeable such as the separator) is deleted/sold, every SPS
-- subsystem holding a reference to it must tear that reference down and sync
-- the teardown. Each domain module registers its own handler at load; a future
-- module (e.g. SPSM_Separator) just registers its own — zero core edits.
-- detachAllFromPlaceable runs the handlers exactly once per placeable (latch),
-- so the duplicate vanilla delete call observed in MP logs no-ops safely.
-- Handlers receive (manager, placeable); each scans its own registries and is
-- idempotent. Handler errors are contained (a broken handler must never abort
-- a sell) and always printed, never debug-gated.
-- ---------------------------------------------------------------------------
SlurryPipeManager.placeableDetachHandlers = {}

function SlurryPipeManager.registerPlaceableDetachHandler(name, fn)
    table.insert(SlurryPipeManager.placeableDetachHandlers, { name = name, fn = fn })
end

function SlurryPipeManager:detachAllFromPlaceable(placeable)
    if placeable == nil or placeable._spsDetachDone == true then return end
    placeable._spsDetachDone = true
    for _, h in ipairs(SlurryPipeManager.placeableDetachHandlers) do
        local ok, err = pcall(h.fn, self, placeable)
        if not ok then
            print(string.format("[SPS] ERROR: placeable detach handler '%s' failed: %s",
                tostring(h.name), tostring(err)))
        end
    end
end

function SlurryPipeManager:unregisterPlaceable(placeable)
    SlurryPipeManager.log("unregisterPlaceable: enter %s", tostring(placeable and placeable.configFileName))
    for i, entry in ipairs(self.registeredPlaceables) do
        if entry.placeable == placeable then
            if entry.sourceEntry ~= nil then
                for j, src in ipairs(self.sourceEntries) do
                    if src == entry.sourceEntry then table.remove(self.sourceEntries, j) break end
                end
            end
            -- [SPS 1.0.0.9.31] Stores 2..n were inserted into self.sourceEntries at
            -- registration alongside the primary; drop them here too or a sold
            -- multi-lagoon placeable leaves dangling sources behind.
            if entry.storeSources ~= nil then
                for k = 2, #entry.storeSources do
                    for j, src in ipairs(self.sourceEntries) do
                        if src == entry.storeSources[k] then table.remove(self.sourceEntries, j) break end
                    end
                end
            end
            -- [SPS 1.0.0.9.3] Run every domain's detach handler (chains anchored
            -- or bonded here, connected strap couplings, sprayer pipes, ...)
            -- BEFORE local teardown. The 1.0.0.9.2 owner-keyed broadcast pre-pass
            -- was relocated into the Couplers handler (SPSM_Couplers.lua).
            self:detachAllFromPlaceable(placeable)
            if entry.storeCouplings ~= nil then
                for _, sc in ipairs(entry.storeCouplings) do
                    -- Disconnect any pipes connected to this coupling
                    if sc.isConnected then
                        -- Close valve first to allow disconnect
                        sc.valveOpen = false
                        if sc.connectedPartnerCoupling ~= nil then
                            sc.connectedPartnerCoupling.valveOpen = false
                        end
                        -- applyDisconnect handles nil vehicle for placeables
                        self:applyDisconnect(nil, sc.id, sc)
                    end
                    -- Remove any pipe chains anchored at this coupling
                    if sc.pipeChain ~= nil and SPSPipeChain ~= nil then
                        SPSPipeChain.delete(sc.pipeChain)
                        sc.pipeChain = nil
                    end
                    if sc.pipeEffects ~= nil then
                        g_effectManager:stopEffects(sc.pipeEffects)
                        g_effectManager:deleteEffects(sc.pipeEffects)
                        sc.pipeEffects = nil
                    end
                    if sc.activatable ~= nil then sc.activatable:delete() end
                    if sc.chainActivatable ~= nil then sc.chainActivatable:delete() end
                end
            end
            -- [SPS 1.0.2.3] animated hide nodes go back where they were
            if self._lidHoseMirrors ~= nil then
                for i = #self._lidHoseMirrors, 1, -1 do
                    local m = self._lidHoseMirrors[i]
                    if m.placeable == entry.placeable then
                        if entityExists(m.source) and entityExists(m.parent) then link(m.parent, m.source, m.index) end
                        if entityExists(m.holder) then delete(m.holder) end
                        table.remove(self._lidHoseMirrors, i)
                    end
                end
            end
            if entry.hiddenNodes ~= nil then
                for _, nodeId in ipairs(entry.hiddenNodes) do
                    if nodeId ~= nil and nodeId ~= 0 then
                        setVisibility(nodeId, true)
                        addToPhysics(nodeId)
                    end
                end
            end
            if entry.hiddenCollisions ~= nil then
                for _, nodeId in ipairs(entry.hiddenCollisions) do
                    if nodeId ~= nil and nodeId ~= 0 then
                        addToPhysics(nodeId)
                    end
                end
            end
            if entry.linkedNodes ~= nil then
                -- [SPS 1.0.0.9.16] HIDE, don't delete. Field log 11:10:03: our
                -- delete() on these injected nodeTree shapes ran during the sell,
                -- and the construction screen's mouse-over highlight was still
                -- holding their ids in the SAME frame -> three
                -- "setShaderParameter: Unknown entity id" stacks per sell
                -- (Placeable.lua:1462 setOverlayColor). The engine reaps the
                -- whole placeable subtree as part of the sell anyway (proven:
                -- it deleted 347 child clones before our hook in earlier logs),
                -- so hiding is leak-free and leaves no dangling id behind.
                for _, nodeId in ipairs(entry.linkedNodes) do
                    if nodeId ~= nil and nodeId ~= 0 and entityExists(nodeId) then
                        setVisibility(nodeId, false)
                    end
                end
            end
            if entry.fixedAgitatorActivatable ~= nil then
                entry.fixedAgitatorActivatable:delete()
                entry.fixedAgitatorActivatable = nil
            end
            -- [SPS 1.0.0.9.27] Buying-station type-switch activatable cleanup.
            if entry.buyStationActivatable ~= nil then
                entry.buyStationActivatable:delete()
                entry.buyStationActivatable = nil
            end
            if SPSFixedAgitator ~= nil and entry.fixedAgitator ~= nil then
                SPSFixedAgitator.cleanup(entry)
            end
            if SPSCrustVegetation ~= nil then
                SPSCrustVegetation.deleteForPlaceable(entry)
            end
            table.remove(self.registeredPlaceables, i)
            return
        end
    end
end

-- ---------------------------------------------------------------------------
-- Save / Load coupling connections
-- ---------------------------------------------------------------------------

-- Called from SPSMod:saveMap. Writes all currently connected couplings to XML.
-- Each connection is identified by the world position of both mount nodes.
-- Position is stable across save/load for both placeables and vehicles
-- (vehicles are at their parked position when saving).
function SlurryPipeManager:saveCouplingConnections(savePath)
    SlurryPipeManager.log("saveCouplingConnections: enter path=%s", tostring(savePath))
    local xmlFile = XMLFile.create("spsSave", savePath, "slurryPipeSystem")
    if xmlFile == nil then
        return
    end

    local idx = 0
    local written = 0

    -- Walk every vehicle coupling. Only write one side (isConnected + pipeId set
    -- means this IS the "A" side that owns the pipeId entry).
    for _, vEntry in ipairs(self.registeredVehicles) do
        for _, c in ipairs(vEntry.couplingEntries) do
            if c.isConnected and c.pipeId ~= nil then
                local partner = c.connectedPartnerCoupling
                if partner ~= nil then
                    local ax, ay, az = getWorldTranslation(c.mountNode)
                    local bx, by, bz = getWorldTranslation(partner.mountNode)
                    local base = string.format("slurryPipeSystem.connections.connection(%d)", idx)
                    xmlFile:setFloat(base .. "#ax", ax)
                    xmlFile:setFloat(base .. "#ay", ay)
                    xmlFile:setFloat(base .. "#az", az)
                    xmlFile:setFloat(base .. "#bx", bx)
                    xmlFile:setFloat(base .. "#by", by)
                    xmlFile:setFloat(base .. "#bz", bz)
                    xmlFile:setBool(base .. "#valveOpen", c.valveOpen == true)
                    local pipeData = self.activePipes[c.pipeId]
                    xmlFile:setFloat(base .. "#colorR", pipeData and pipeData.colorR or self.currentPipeColor.r)
                    xmlFile:setFloat(base .. "#colorG", pipeData and pipeData.colorG or self.currentPipeColor.g)
                    xmlFile:setFloat(base .. "#colorB", pipeData and pipeData.colorB or self.currentPipeColor.b)
                    idx = idx + 1
                    written = written + 1
                end
            end
        end
    end

    -- Save pipe chains — skip empty chains (no segments, no docking station)
    local chainSaveIdx = 0
    for _, chain in ipairs(self.pipeChains) do
        local data = chain:getSaveData()
        if #data.segments == 0 and not data.hasDockingStation then
        else
            local base = string.format("slurryPipeSystem.chains.chain(%d)", chainSaveIdx)
            xmlFile:setFloat(base .. "#anchorX",           data.anchorX)
            xmlFile:setFloat(base .. "#anchorY",           data.anchorY)
            xmlFile:setFloat(base .. "#anchorZ",           data.anchorZ)
            xmlFile:setBool(base  .. "#hasDockingStation", data.hasDockingStation)
            xmlFile:setBool(base  .. "#localStart", data.localStart == true)
            if data.chainStartX ~= nil then
                xmlFile:setFloat(base .. "#chainStartX",  data.chainStartX)
                xmlFile:setFloat(base .. "#chainStartY",  data.chainStartY)
                xmlFile:setFloat(base .. "#chainStartZ",  data.chainStartZ)
                xmlFile:setFloat(base .. "#chainStartRY", data.chainStartRY)
                -- [SPS DIAG/FIX] Persist full chain-start rotation (see SPSPipeChain
                -- getSaveData/restoreFromSaveData). Optional attributes — old saves
                -- and readers without them fall back to yaw-only behaviour.
                if data.chainStartRX ~= nil then
                    xmlFile:setFloat(base .. "#chainStartRX", data.chainStartRX)
                end
                if data.chainStartRZ ~= nil then
                    xmlFile:setFloat(base .. "#chainStartRZ", data.chainStartRZ)
                end
            end
            if data.hasDockingStation then
                xmlFile:setFloat(base .. "#dsSaveX",  data.dsSaveX)
                xmlFile:setFloat(base .. "#dsSaveY",  data.dsSaveY)
                xmlFile:setFloat(base .. "#dsSaveZ",  data.dsSaveZ)
                xmlFile:setFloat(base .. "#dsSaveRX", data.dsSaveRX)
                xmlFile:setFloat(base .. "#dsSaveRY", data.dsSaveRY)
                xmlFile:setFloat(base .. "#dsSaveRZ", data.dsSaveRZ)
            end
            for segIdx, segData in ipairs(data.segments) do
                local segBase = string.format(base .. ".segment(%d)", segIdx - 1)
                xmlFile:setFloat(segBase .. "#x",      segData.x)
                xmlFile:setFloat(segBase .. "#y",      segData.y)
                xmlFile:setFloat(segBase .. "#z",      segData.z)
                xmlFile:setFloat(segBase .. "#rx",     segData.rx)
                xmlFile:setFloat(segBase .. "#ry",     segData.ry)
                xmlFile:setFloat(segBase .. "#rz",     segData.rz)
                xmlFile:setFloat(segBase .. "#colorR", segData.colorR or self.currentPipeColor.r)
                xmlFile:setFloat(segBase .. "#colorG", segData.colorG or self.currentPipeColor.g)
                xmlFile:setFloat(segBase .. "#colorB", segData.colorB or self.currentPipeColor.b)
            end
            chainSaveIdx = chainSaveIdx + 1
        end
    end

    -- Save deployed couplings
    local deployIdx = 0
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.storeCouplings ~= nil then
            for _, sc in ipairs(pEntry.storeCouplings) do
            if sc.deployable and sc.isDeployed and sc.mountNode ~= nil then
                local wx, wy, wz = getWorldTranslation(sc.mountNode)
                local base = string.format("slurryPipeSystem.deployedCouplings.coupling(%d)", deployIdx)
                xmlFile:setFloat(base .. "#x",  wx)
                xmlFile:setFloat(base .. "#y",  wy)
                xmlFile:setFloat(base .. "#z",  wz)
                xmlFile:setInt(base .. "#id",   sc.id)
                deployIdx = deployIdx + 1
            end
        end
        end  -- Close if pEntry.storeCouplings ~= nil
    end

    -- Save per-vehicle pump direction (FILL/DISCHARGE), keyed by component world
    -- position + configFileName (mirrors how connections are position-keyed).
    -- Restored in tryResolvePendingConnections by nearest position + config match.
    local pumpIdx = 0
    for _, vEntry in ipairs(self.registeredVehicles) do
        local state = vEntry.state
        local veh   = vEntry.vehicle
        if state ~= nil and state.direction ~= nil
        and veh ~= nil and veh.components ~= nil and veh.components[1] ~= nil then
            local wx, wy, wz = getWorldTranslation(veh.components[1].node)
            local base = string.format("slurryPipeSystem.pumpStates.pumpState(%d)", pumpIdx)
            xmlFile:setFloat (base .. "#x",         wx)
            xmlFile:setFloat (base .. "#y",         wy)
            xmlFile:setFloat (base .. "#z",         wz)
            xmlFile:setString(base .. "#config",    tostring(veh.configFileName))
            xmlFile:setInt   (base .. "#direction", state.direction)
            -- [SPS 1.0.1.8] the vehicle's own valve (fill-arm cab valve, conduit pump, pump mixer button)
            xmlFile:setBool  (base .. "#valveOpen", state.valveOpen == true)
            -- [SPS 1.0.2.0] walk-up animation controls (TSA spout): "name=time name=time"
            if vEntry.animationControlEntries ~= nil and #vEntry.animationControlEntries > 0
            and veh.getAnimationExists ~= nil and veh.getAnimationTime ~= nil then
                local parts = {}
                for _, ac in ipairs(vEntry.animationControlEntries) do
                    if veh:getAnimationExists(ac.animName) then
                        table.insert(parts, string.format("%s=%.3f", ac.animName, veh:getAnimationTime(ac.animName) or 0))
                    end
                end
                if #parts > 0 then xmlFile:setString(base .. "#animControls", table.concat(parts, " ")) end
            end
            pumpIdx = pumpIdx + 1
        end
    end

    xmlFile:setInt("slurryPipeSystem#selectedColorIndex", self.currentPipeColorIndex)
    xmlFile:setBool("slurryPipeSystem#realismEnabled", self.realismEnabled)
    xmlFile:setBool("slurryPipeSystem#ibcPersistWhenEmpty", self.ibcPersistWhenEmpty == true)
    xmlFile:setBool("slurryPipeSystem#tubPersistWhenEmpty", self.tubPersistWhenEmpty == true)   -- [SPS 1.0.2.1]
    xmlFile:setBool("slurryPipeSystem#featureThicknessFlow", self.featureToggles.thicknessFlow ~= false)
    xmlFile:setBool("slurryPipeSystem#featureBlockages",     self.featureToggles.blockages     ~= false)
    xmlFile:setBool("slurryPipeSystem#featureLengthFalloff", self.featureToggles.lengthFalloff ~= false)
    xmlFile:setBool("slurryPipeSystem#featureChemMixing",    self.featureToggles.chemMixing == true)
    xmlFile:setInt("slurryPipeSystem#featureChemRatio",      tonumber(self.featureToggles.chemRatio) or 9)   -- [SPS CHEM 2026-11-05]
    xmlFile:setInt("slurryPipeSystem#featureChemRinses",     tonumber(self.featureToggles.chemRinses) or 3)  -- [SPS CHEM 2026-11-06]
    xmlFile:setBool("slurryPipeSystem#featureWashoutValveManual", self.featureToggles.washoutValveManual == true)   -- [SPS CHEM 2026-11-07]
    -- [SPS 1.0.1.8] Shear bolt master switch was synced but never saved, so it came back ON after every load.
    xmlFile:setBool("slurryPipeSystem#shearBoltEnabled", self.shearBoltEnabled ~= false)
    -- [SPS 1.0.1.8] Pipe mode (false = original system, true = physical pipes only).
    xmlFile:setBool("slurryPipeSystem#physicalPipesEnabled", self.physicalPipesEnabled == true)
    xmlFile:setBool("slurryPipeSystem#pipeModeChosen", self.pipeModeChosen == true)
    -- [SPS 1.0.2.0] Pipe dirt on/off + speed
    xmlFile:setBool("slurryPipeSystem#hoseDirtEnabled", self.hoseDirtEnabled ~= false)
    xmlFile:setFloat("slurryPipeSystem#hoseDirtSpeed", self.hoseDirtSpeed or 1.0)
    xmlFile:setBool("slurryPipeSystem#spillEnabled", self.spillEnabled == true)   -- [SPS 1.0.2.0] pipe leakage
    -- [SPS 1.0.0.10.4] Stamp the two-pool model version this save was written by, so
    -- a later load can tell a pre-fix `solids` value (inflated, because pumping never
    -- removed dry matter) from a legitimate one. Absent on every existing save, which
    -- the loader reads back as version 1 and repairs once.
    xmlFile:setInt("slurryPipeSystem#poolModelVersion", SlurryPipeManager.POOL_MODEL_VERSION)

    local hs = self.hudSettings or {}
    xmlFile:setBool ("slurryPipeSystem#hudEnabled", hs.enabled ~= false)
    xmlFile:setBool ("slurryPipeSystem#hudImage",   hs.image   ~= false)
    xmlFile:setBool ("slurryPipeSystem#hudFill",    hs.fill    ~= false)
    xmlFile:setBool ("slurryPipeSystem#hudCrust",   hs.crust   ~= false)
    xmlFile:setBool ("slurryPipeSystem#hudThick",   hs.thick   ~= false)
    xmlFile:setBool ("slurryPipeSystem#hudRisk",    hs.risk    ~= false)
    xmlFile:setBool ("slurryPipeSystem#hudPump",    hs.pump    ~= false)
    xmlFile:setFloat("slurryPipeSystem#hudScale",   hs.scale or 1.0)
    if hs.posX ~= nil then xmlFile:setFloat("slurryPipeSystem#hudPosX", hs.posX) end
    if hs.posY ~= nil then xmlFile:setFloat("slurryPipeSystem#hudPosY", hs.posY) end
    -- [SPS 1.0.2.0] leak puddles survive a reload
    if SPSSpill ~= nil and SPSSpill.saveToXML ~= nil then SPSSpill.saveToXML(xmlFile) end
    -- [SPS 1.0.2.0] OPEN VALVES WITH NO PIPE (William 2026-11-02: "close this gap"): a manual coupler / store coupler /
    -- 80 mm fitting valve left open with nothing plugged in. Valves on plugged pipe ends travel with the pipe
    -- (SPSHoseItem save data -> _physValveRestores); connected pairs with the original connections; rear-panel valves with
    -- the pump states. Keyed by the owner's savegame uniqueId + coupling id; re-applied by _physTryRestoreValves.
    do
        local vIdx = 0
        local function put(owner, c, isPlaceable, isLane)
            if owner == nil or owner.getUniqueId == nil then return end
            local uid = owner:getUniqueId()
            if uid == nil then return end
            local base = string.format("slurryPipeSystem.openValves.valve(%d)", vIdx)
            xmlFile:setString(base .. "#owner", uid)
            xmlFile:setInt(base .. "#couplingId", c.id)
            xmlFile:setBool(base .. "#isPlaceable", isPlaceable == true)
            xmlFile:setBool(base .. "#isLane", isLane == true)
            vIdx = vIdx + 1
        end
        for _, vEntry in ipairs(self.registeredVehicles) do
            for _, c in ipairs(vEntry.couplingEntries or {}) do
                if c.valveOpen and not c.isConnected and c.physPipe == nil and c.valveType == SPS_VALVE_TYPE_MANUAL
                   and not c.valveFromRearControl and not c.isChainTerminus and not c.isChainStart then
                    put(vEntry.vehicle, c, false, false)
                end
            end
        end
        for _, pEntry in ipairs(self.registeredPlaceables) do
            for _, sc in ipairs(pEntry.storeCouplings or {}) do
                if sc.valveOpen and not sc.isConnected and sc.physPipe == nil then put(pEntry.placeable, sc, true, false) end
            end
        end
        for _, pEntry in ipairs(self.registeredLiquidLanePlaceables or {}) do
            for _, c in ipairs(pEntry.couplings or {}) do
                if c.ballValveOpen and not c.isConnected and c.physPipe == nil then put(pEntry.placeable, c, true, true) end
            end
        end
        for _, vEntry in ipairs(self.registeredLiquidLaneVehicles or {}) do
            for _, c in ipairs(vEntry.couplings or {}) do
                if c.ballValveOpen and not c.isConnected and c.physPipe == nil and c.bridgeCoupling == nil then put(vEntry.object, c, false, true) end
            end
        end
    end

    -- [SPS 1.0.2.2 IC] pipe hanger rows (William 2026-12-13: "closed, saved, reloaded - back open"). AnimatedVehicle
    -- saves nothing and resets every animation to time 0 at load, so each row that is NOT at time 0 is written here
    -- (owner uniqueId + animation name) and put back by _physTryRestoreHangers.
    do
        local hIdx, seen = 0, {}
        for _, ph in ipairs(self.pipeHolderEntries or {}) do
            local v = ph.vehicle
            if v ~= nil and v.getUniqueId ~= nil and v.getAnimationTime ~= nil and v.getAnimationExists ~= nil then
                local uid = v:getUniqueId()
                for _, sl in ipairs(ph.slots or {}) do
                    local a = sl.hangerAnim
                    if uid ~= nil and a ~= nil and not seen[uid .. "|" .. a] and v:getAnimationExists(a) then
                        seen[uid .. "|" .. a] = true
                        if (v:getAnimationTime(a) or 0) >= 0.5 then
                            local base = string.format("slurryPipeSystem.hangerRows.row(%d)", hIdx)
                            xmlFile:setString(base .. "#owner", uid)
                            xmlFile:setString(base .. "#animation", a)
                            hIdx = hIdx + 1
                        end
                    end
                end
            end
        end
    end

    -- Save per-placeable slurry thickness and day counter
    -- [SPS 1.0.0.9.31] One entry PER STORE, not per placeable. Entries are keyed by
    -- placeable world position plus #storeId, because a multi-lagoon placeable has
    -- several independent dry-matter pools at one position and the position alone can
    -- no longer identify which. #storeId is omitted (read back as 0) for a legacy
    -- single-store placeable, and the loader treats 0 as "the primary store", so old
    -- savegames restore unchanged.
    local thickIdx = 0
    for _, pEntry in ipairs(self.registeredPlaceables) do
        local wx, wy, wz = 0, 0, 0
        if pEntry.placeable ~= nil and pEntry.placeable.components ~= nil
        and pEntry.placeable.components[1] ~= nil then
            wx, wy, wz = getWorldTranslation(pEntry.placeable.components[1].node)
        end
        for _, se in ipairs(self:getStoreSources(pEntry)) do
            if se.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
                local base = string.format("slurryPipeSystem.thicknesses.entry(%d)", thickIdx)
                xmlFile:setFloat(base .. "#px",            wx)
                xmlFile:setFloat(base .. "#py",            wy)
                xmlFile:setFloat(base .. "#pz",            wz)
                xmlFile:setFloat(base .. "#solids",        se.solids or 0)
                xmlFile:setFloat(base .. "#settle",        se.settle or 0)
                xmlFile:setInt(base   .. "#dayCount",      se.thicknessDayCount or 0)
                if se.storeId ~= nil then
                    xmlFile:setInt(base .. "#storeId",     se.storeId)
                end
                thickIdx = thickIdx + 1
            end
        end
    end

    -- Save connector/valve animation state for every coupling that has one.
    -- Coupling id alone is not unique, so we also save owner type and mount-node position.
    local animIdx = 0
    local function writeAnimState(aBase, slotIndex, slotName, inst)
        if SPSCouplerAnimator == nil or SPSCouplerAnimator.getSaveState == nil then return slotIndex end
        local state = SPSCouplerAnimator.getSaveState(inst)
        if state == nil then return slotIndex end

        local oBase = string.format(aBase .. ".animatedObject(%d)", slotIndex)
        xmlFile:setString(oBase .. "#id",        slotName)
        xmlFile:setInt(oBase    .. "#animId",    state.animId or 0)
        xmlFile:setFloat(oBase  .. "#time",      state.time or 0)
        xmlFile:setInt(oBase    .. "#direction", state.direction or 0)
        xmlFile:setBool(oBase   .. "#playing",   state.playing == true)
        return slotIndex + 1
    end

    local function saveCouplingAnim(c, ownerType)
        if c == nil or c.mountNode == nil or c.mountNode == 0 or not entityExists(c.mountNode) then return end
        if c.connectorAnim == nil and c.valveAnim == nil then return end

        local wx, wy, wz = getWorldTranslation(c.mountNode)
        local aBase = string.format("slurryPipeSystem.couplerAnimations.entry(%d)", animIdx)
        xmlFile:setString(aBase .. "#ownerType", ownerType)
        xmlFile:setFloat(aBase  .. "#x",         wx)
        xmlFile:setFloat(aBase  .. "#y",         wy)
        xmlFile:setFloat(aBase  .. "#z",         wz)
        xmlFile:setInt(aBase    .. "#id",        c.id or -9999)

        local slotIndex = 0
        slotIndex = writeAnimState(aBase, slotIndex, "connector", c.connectorAnim)
        slotIndex = writeAnimState(aBase, slotIndex, "valve",     c.valveAnim)
        if slotIndex > 0 then animIdx = animIdx + 1 end
    end

    for _, vEntry in ipairs(self.registeredVehicles) do
        for _, c in ipairs(vEntry.couplingEntries) do saveCouplingAnim(c, "vehicle") end
    end
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.storeCouplings ~= nil then
            for _, c in ipairs(pEntry.storeCouplings) do saveCouplingAnim(c, "placeable") end
        end
    end
    for _, c in ipairs(self.chainTerminusEntries) do saveCouplingAnim(c, "chain") end

    -- Save sprayer vehicle animation states
    local sprayerAnimIdx = 0
    for _, sEntry in ipairs(self.registeredSprayerVehicles) do
        local vehicle = sEntry.object
        if vehicle ~= nil and vehicle.getAnimationExists ~= nil and vehicle.rootNode ~= nil and entityExists(vehicle.rootNode) then
            -- [SPS 1.0.2.0] the door (loadAnimation) AND every walk-up animation (chem bowl)
            local names = {}
            if sEntry.state.loadAnimName ~= nil then table.insert(names, sEntry.state.loadAnimName) end
            for _, aca in ipairs(sEntry.animationControlActivatables or {}) do
                if aca.animName ~= nil then table.insert(names, aca.animName) end
            end
            local vx, vy, vz = getWorldTranslation(vehicle.rootNode)
            for _, animName in ipairs(names) do
                if vehicle:getAnimationExists(animName) then
                    local base = string.format("slurryPipeSystem.sprayerAnimations.sprayerAnimation(%d)", sprayerAnimIdx)
                    xmlFile:setFloat(base .. "#x", vx)
                    xmlFile:setFloat(base .. "#y", vy)
                    xmlFile:setFloat(base .. "#z", vz)
                    xmlFile:setString(base .. "#animName", animName)
                    xmlFile:setFloat(base .. "#animTime", vehicle:getAnimationTime(animName))
                    sprayerAnimIdx = sprayerAnimIdx + 1
                end
            end
        end
    end

    -- [SPS MKS8 2026-11-10] ...and the door of every liquid-lane vehicle with a loadAnimation (restored the same way)
    for _, lEntry in ipairs(self.registeredLiquidLaneVehicles or {}) do
        local vehicle  = lEntry.object
        local animName = lEntry.state ~= nil and lEntry.state.loadAnimName or nil
        if animName ~= nil and vehicle ~= nil and vehicle.getAnimationExists ~= nil and vehicle:getAnimationExists(animName)
        and vehicle.rootNode ~= nil and entityExists(vehicle.rootNode) then
            local vx, vy, vz = getWorldTranslation(vehicle.rootNode)
            local base = string.format("slurryPipeSystem.sprayerAnimations.sprayerAnimation(%d)", sprayerAnimIdx)
            xmlFile:setFloat(base .. "#x", vx); xmlFile:setFloat(base .. "#y", vy); xmlFile:setFloat(base .. "#z", vz)
            xmlFile:setString(base .. "#animName", animName)
            xmlFile:setFloat(base .. "#animTime", vehicle:getAnimationTime(animName))
            sprayerAnimIdx = sprayerAnimIdx + 1
        end
    end

    -- [SPS 1.0.0.9.5] Dynamic sprayer compartments (locked type + level per coupler).
    -- [SPS 1.0.1.8] Hoses survive a reload on every lane (William): sprayer + liquid lanes.
    if self._saveSprayerConnections ~= nil then self:_saveSprayerConnections(xmlFile) end
    if self._saveLiquidLaneConnections ~= nil then self:_saveLiquidLaneConnections(xmlFile) end
    if self._saveSprayerChem ~= nil then self:_saveSprayerChem(xmlFile) end
    if self._saveSprayerCompartments ~= nil then
        self:_saveSprayerCompartments(xmlFile)
    end
    -- [SPS 1.0.0.9.13] Vehicle WATER levels (vanilla discards them on reload
    -- because SPS grants WATER support after the savegame restore).
    self:_saveVehicleWaterLevels(xmlFile)

    xmlFile:save()
    xmlFile:delete()
end

-- Called from SPSMod:loadMap after manager is ready.
-- Populates pendingConnections. Each entry is resolved as couplings register.
function SlurryPipeManager:loadCouplingConnections(savePath)
    SlurryPipeManager.log("loadCouplingConnections: enter path=%s", tostring(savePath))
    if not fileExists(savePath) then
        return
    end

    local xmlFile = XMLFile.load("spsSave", savePath)
    if xmlFile == nil then
        return
    end

    -- [SPS 1.0.0.9.5] Dynamic sprayer compartments -> pending, applied at register.
    -- [SPS 1.0.1.8] Saved hoses on the sprayer and liquid lanes -> pending, position-matched at register.
    if self._loadSprayerConnections ~= nil then self:_loadSprayerConnections(xmlFile) end
    if self._loadLiquidLaneConnections ~= nil then self:_loadLiquidLaneConnections(xmlFile) end
    if self._loadSprayerChem ~= nil then self:_loadSprayerChem(xmlFile) end
    if self._loadSprayerCompartments ~= nil then
        self:_loadSprayerCompartments(xmlFile)
    end
    -- [SPS 1.0.0.9.13] Vehicle WATER levels -> pending, applied at registerVehicle.
    self:_loadVehicleWaterLevels(xmlFile)
    self.pendingConnections = {}
    local idx = 0
    while true do
        local base = string.format("slurryPipeSystem.connections.connection(%d)", idx)
        if not xmlFile:hasProperty(base) then break end
        local pending = {
            ax        = xmlFile:getFloat(base .. "#ax", 0),
            ay        = xmlFile:getFloat(base .. "#ay", 0),
            az        = xmlFile:getFloat(base .. "#az", 0),
            bx        = xmlFile:getFloat(base .. "#bx", 0),
            by        = xmlFile:getFloat(base .. "#by", 0),
            bz        = xmlFile:getFloat(base .. "#bz", 0),
            valveOpen = xmlFile:getBool(base .. "#valveOpen", false),
            colorR    = xmlFile:getFloat(base .. "#colorR", nil),
            colorG    = xmlFile:getFloat(base .. "#colorG", nil),
            colorB    = xmlFile:getFloat(base .. "#colorB", nil),
        }
        table.insert(self.pendingConnections, pending)
        idx = idx + 1
    end

    -- Restore selected colour index
    local savedIndex = xmlFile:getInt("slurryPipeSystem#selectedColorIndex", 1)
    self:setCurrentPipeColor(savedIndex)
    -- [SPS 1.0.2.0] leak puddles (server list; re-sent to the clients on the first update)
    if SPSSpill ~= nil and SPSSpill.loadFromXML ~= nil then SPSSpill.loadFromXML(xmlFile) end
    -- [SPS 1.0.2.0] open valves with no pipe: queued for _physTryRestoreValves (the owner object resolves by its
    -- uniqueId once it exists; each entry gives up after SPS_PHYS_RESTORE_TICKS)
    do
        local vIdx, n = 0, 0
        while true do
            local base = string.format("slurryPipeSystem.openValves.valve(%d)", vIdx)
            if not xmlFile:hasProperty(base) then break end
            local uid = xmlFile:getString(base .. "#owner", nil)
            if uid ~= nil then
                self._physValveRestores = self._physValveRestores or {}
                table.insert(self._physValveRestores, {
                    ownerId = uid, couplingId = xmlFile:getInt(base .. "#couplingId", 1),
                    isPlaceable = xmlFile:getBool(base .. "#isPlaceable", false), isLane = xmlFile:getBool(base .. "#isLane", false),
                    isSprayer = false, noPipe = true, ticks = 0,
                })
                n = n + 1
            end
            vIdx = vIdx + 1
        end
        if n > 0 then print(string.format("[SPS] %d open valve(s) with no pipe queued for restore", n)) end
    end
    -- [SPS 1.0.2.2 IC] pipe hanger rows saved away from animation time 0 (see saveCouplingConnections)
    do
        local hIdx = 0
        while true do
            local base = string.format("slurryPipeSystem.hangerRows.row(%d)", hIdx)
            if not xmlFile:hasProperty(base) then break end
            local uid, a = xmlFile:getString(base .. "#owner", nil), xmlFile:getString(base .. "#animation", nil)
            if uid ~= nil and a ~= nil then
                self._physHangerRestores = self._physHangerRestores or {}
                table.insert(self._physHangerRestores, { ownerId = uid, anim = a, ticks = 0 })
            end
            hIdx = hIdx + 1
        end
        if hIdx > 0 then print(string.format("[SPS] %d pipe hanger row(s) queued for restore", hIdx)) end
    end

    -- Load chain data
    self.pendingChains = {}
    local chainIdx = 0
    while true do
        local base = string.format("slurryPipeSystem.chains.chain(%d)", chainIdx)
        if not xmlFile:hasProperty(base) then break end
        local chainData = {
            anchorX           = xmlFile:getFloat(base .. "#anchorX", 0),
            anchorY           = xmlFile:getFloat(base .. "#anchorY", 0),
            anchorZ           = xmlFile:getFloat(base .. "#anchorZ", 0),
            hasDockingStation = xmlFile:getBool(base .. "#hasDockingStation", false),
            localStart        = xmlFile:getBool(base .. "#localStart", false),
            dsSaveX           = xmlFile:getFloat(base .. "#dsSaveX",  0),
            dsSaveY           = xmlFile:getFloat(base .. "#dsSaveY",  0),
            dsSaveZ           = xmlFile:getFloat(base .. "#dsSaveZ",  0),
            dsSaveRX          = xmlFile:getFloat(base .. "#dsSaveRX", 0),
            dsSaveRY          = xmlFile:getFloat(base .. "#dsSaveRY", 0),
            dsSaveRZ          = xmlFile:getFloat(base .. "#dsSaveRZ", 0),
            segments          = {},
        }
        if xmlFile:hasProperty(base .. "#chainStartX") then
            chainData.chainStartX  = xmlFile:getFloat(base .. "#chainStartX",  0)
            chainData.chainStartY  = xmlFile:getFloat(base .. "#chainStartY",  0)
            chainData.chainStartZ  = xmlFile:getFloat(base .. "#chainStartZ",  0)
            chainData.chainStartRY = xmlFile:getFloat(base .. "#chainStartRY", 0)
            -- [SPS DIAG/FIX] Full chain-start rotation. Read only when present so
            -- older saves leave chainStartRX/RZ nil and restore keeps yaw-only.
            if xmlFile:hasProperty(base .. "#chainStartRX") then
                chainData.chainStartRX = xmlFile:getFloat(base .. "#chainStartRX", 0)
            end
            if xmlFile:hasProperty(base .. "#chainStartRZ") then
                chainData.chainStartRZ = xmlFile:getFloat(base .. "#chainStartRZ", 0)
            end
        end
        local segIdx = 0
        while true do
            local segBase = string.format(base .. ".segment(%d)", segIdx)
            if not xmlFile:hasProperty(segBase) then break end
            table.insert(chainData.segments, {
                x      = xmlFile:getFloat(segBase .. "#x",      0),
                y      = xmlFile:getFloat(segBase .. "#y",      0),
                z      = xmlFile:getFloat(segBase .. "#z",      0),
                rx     = xmlFile:getFloat(segBase .. "#rx",     0),
                ry     = xmlFile:getFloat(segBase .. "#ry",     0),
                rz     = xmlFile:getFloat(segBase .. "#rz",     0),
                colorR = xmlFile:getFloat(segBase .. "#colorR", nil),
                colorG = xmlFile:getFloat(segBase .. "#colorG", nil),
                colorB = xmlFile:getFloat(segBase .. "#colorB", nil),
            })
            segIdx = segIdx + 1
        end
        -- Skip empty chains (no segments, no docking station) — nothing to restore
        if #chainData.segments == 0 and not chainData.hasDockingStation then
        else
            table.insert(self.pendingChains, chainData)
        end
        chainIdx = chainIdx + 1
    end

    -- Load deployed couplings
    self.pendingDeployedCouplings = {}
    local deployIdx = 0
    while true do
        local base = string.format("slurryPipeSystem.deployedCouplings.coupling(%d)", deployIdx)
        if not xmlFile:hasProperty(base) then break end
        table.insert(self.pendingDeployedCouplings, {
            x  = xmlFile:getFloat(base .. "#x",  0),
            y  = xmlFile:getFloat(base .. "#y",  0),
            z  = xmlFile:getFloat(base .. "#z",  0),
            id = xmlFile:getInt(base .. "#id",   0),
        })
        deployIdx = deployIdx + 1
    end

    -- Load per-vehicle pump direction (applied in tryResolvePendingConnections).
    self.pendingPumpStates = {}
    local pumpIdx = 0
    while true do
        local base = string.format("slurryPipeSystem.pumpStates.pumpState(%d)", pumpIdx)
        if not xmlFile:hasProperty(base) then break end
        table.insert(self.pendingPumpStates, {
            x         = xmlFile:getFloat(base  .. "#x", 0),
            y         = xmlFile:getFloat(base  .. "#y", 0),
            z         = xmlFile:getFloat(base  .. "#z", 0),
            config    = xmlFile:getString(base .. "#config", nil),
            direction = xmlFile:getInt(base    .. "#direction", SPS_DIRECTION_FILL),
            valveOpen = xmlFile:getBool(base   .. "#valveOpen", false),
            animControls = xmlFile:getString(base .. "#animControls", nil),   -- [SPS 1.0.2.0]
        })
        pumpIdx = pumpIdx + 1
    end

    -- Restore realism settings. Back-compat: older saves used #agitationEnabled as
    -- the single master, so fall back to it for the master's default.
    local legacyMaster = xmlFile:getBool("slurryPipeSystem#agitationEnabled", true)
    self.realismEnabled = xmlFile:getBool("slurryPipeSystem#realismEnabled", legacyMaster)
    self.ibcPersistWhenEmpty = xmlFile:getBool("slurryPipeSystem#ibcPersistWhenEmpty", false)
    self:applyIbcPersistSetting()
    self.tubPersistWhenEmpty = xmlFile:getBool("slurryPipeSystem#tubPersistWhenEmpty", false)   -- [SPS 1.0.2.1]
    if self.applyTubPersistSetting ~= nil then self:applyTubPersistSetting() end
    self.featureToggles = self.featureToggles or {}
    self.featureToggles.thicknessFlow = xmlFile:getBool("slurryPipeSystem#featureThicknessFlow", true)
    self.featureToggles.blockages     = xmlFile:getBool("slurryPipeSystem#featureBlockages",     true)
    self.featureToggles.lengthFalloff = xmlFile:getBool("slurryPipeSystem#featureLengthFalloff", true)
    self.featureToggles.chemMixing    = xmlFile:getBool("slurryPipeSystem#featureChemMixing",    false)
    self.featureToggles.chemRatio     = xmlFile:getInt("slurryPipeSystem#featureChemRatio",      9)   -- [SPS CHEM 2026-11-05]
    self.featureToggles.chemRinses    = math.clamp(xmlFile:getInt("slurryPipeSystem#featureChemRinses", 3), 1, 3)   -- [SPS CHEM 2026-11-06]
    self.featureToggles.washoutValveManual = xmlFile:getBool("slurryPipeSystem#featureWashoutValveManual", false)   -- [SPS CHEM 2026-11-07]
    -- [SPS 1.0.1.8] Restore the shear bolt master switch (absent on older saves => stays ON).
    self.shearBoltEnabled = xmlFile:getBool("slurryPipeSystem#shearBoltEnabled", true)
    -- [SPS 1.0.1.8] Pipe mode (absent on older saves => original system).
    self.physicalPipesEnabled = xmlFile:getBool("slurryPipeSystem#physicalPipesEnabled", false)
    self.pipeModeChosen = xmlFile:getBool("slurryPipeSystem#pipeModeChosen", false)
    -- [SPS 1.0.2.0] Pipe dirt (absent on older saves => on, normal speed)
    self.hoseDirtEnabled = xmlFile:getBool("slurryPipeSystem#hoseDirtEnabled", true)
    self.hoseDirtSpeed   = math.clamp(xmlFile:getFloat("slurryPipeSystem#hoseDirtSpeed", 1.0) or 1.0, 0.1, 5.0)
    self.spillEnabled    = xmlFile:getBool("slurryPipeSystem#spillEnabled", false)   -- [SPS 1.0.2.0] pipe leakage (default off)
    -- [SPS 1.0.0.10.4] Two-pool model version of THIS savegame. Missing on every save
    -- written before the fix, so the default of 1 is what flags them for repair. Left
    -- nil when no save file is read at all (brand-new game), which the restore path
    -- treats as "already current" so nothing is touched.
    self._loadedPoolModelVersion = xmlFile:getInt("slurryPipeSystem#poolModelVersion", 1)
    if self._loadedPoolModelVersion < SlurryPipeManager.POOL_MODEL_VERSION then
        print(string.format("[SPS] savegame two-pool model v%d < v%d — store dry-matter pools will be repaired on first update",
            self._loadedPoolModelVersion, SlurryPipeManager.POOL_MODEL_VERSION))
    end

    self.hudSettings = self.hudSettings or {}
    local hs = self.hudSettings
    hs.enabled = xmlFile:getBool("slurryPipeSystem#hudEnabled", true)
    hs.image   = xmlFile:getBool("slurryPipeSystem#hudImage",   true)
    hs.fill    = xmlFile:getBool("slurryPipeSystem#hudFill",    true)
    hs.crust   = xmlFile:getBool("slurryPipeSystem#hudCrust",   true)
    hs.thick   = xmlFile:getBool("slurryPipeSystem#hudThick",   true)
    hs.risk    = xmlFile:getBool("slurryPipeSystem#hudRisk",    true)
    hs.pump    = xmlFile:getBool("slurryPipeSystem#hudPump",    true)
    hs.scale   = xmlFile:getFloat("slurryPipeSystem#hudScale",  1.0)
    if xmlFile:hasProperty("slurryPipeSystem#hudPosX") then hs.posX = xmlFile:getFloat("slurryPipeSystem#hudPosX", 0.5) end
    if xmlFile:hasProperty("slurryPipeSystem#hudPosY") then hs.posY = xmlFile:getFloat("slurryPipeSystem#hudPosY", 0.985) end
    -- [SPS 1.0.0.9.30] The savegame HUD/colour keys above are legacy (they are
    -- shared across all players). Re-apply the per-user file on top so each
    -- player's own preferences win on every machine, host included.
    self:loadUserSettings()

    -- Load thickness data into a pending map keyed by rounded placeable position
    -- Actual application happens in tryResolvePendingConnections after placeables register
    self._pendingThickness = {}
    local thickIdx = 0
    while true do
        local base = string.format("slurryPipeSystem.thicknesses.entry(%d)", thickIdx)
        if not xmlFile:hasProperty(base) then break end
        local hasPools = xmlFile:hasProperty(base .. "#solids")
        table.insert(self._pendingThickness, {
            px        = xmlFile:getFloat(base .. "#px",        0),
            py        = xmlFile:getFloat(base .. "#py",        0),
            pz        = xmlFile:getFloat(base .. "#pz",        0),
            hasPools  = hasPools,
            solids    = xmlFile:getFloat(base .. "#solids",    0),
            settle    = xmlFile:getFloat(base .. "#settle",    0),
            thickness = xmlFile:getFloat(base .. "#thickness", 0),
            dayCount  = xmlFile:getInt(base   .. "#dayCount",  0),
            -- 0 = legacy entry with no store id: applies to the primary store.
            storeId   = xmlFile:getInt(base   .. "#storeId",   0),
        })
        thickIdx = thickIdx + 1
    end

    -- Load saved coupler animation states.  New format stores owner/position and
    -- per-animation time/direction.  Old #connected saves are still accepted.
    self._pendingCouplerAnims = {}
    local animLoadIdx = 0
    while true do
        local aBase = string.format("slurryPipeSystem.couplerAnimations.entry(%d)", animLoadIdx)
        if not xmlFile:hasProperty(aBase) then break end

        local entry = {
            ownerType = xmlFile:getString(aBase .. "#ownerType", nil),
            x         = xmlFile:getFloat(aBase .. "#x", 0),
            y         = xmlFile:getFloat(aBase .. "#y", 0),
            z         = xmlFile:getFloat(aBase .. "#z", 0),
            id        = xmlFile:getInt(aBase .. "#id", -9999),
            objects   = {},
            applied   = false,
        }

        local objIdx = 0
        while true do
            local oBase = string.format(aBase .. ".animatedObject(%d)", objIdx)
            if not xmlFile:hasProperty(oBase) then break end
            local slotName = xmlFile:getString(oBase .. "#id", "")
            entry.objects[slotName] = {
                animId    = xmlFile:getInt(oBase .. "#animId", 0),
                time      = xmlFile:getFloat(oBase .. "#time", 0),
                direction = xmlFile:getInt(oBase .. "#direction", 0),
                playing   = xmlFile:getBool(oBase .. "#playing", false),
            }
            objIdx = objIdx + 1
        end

        if objIdx == 0 and xmlFile:hasProperty(aBase .. "#connected") then
            entry.legacyConnected = xmlFile:getBool(aBase .. "#connected", false)
        end

        table.insert(self._pendingCouplerAnims, entry)
        animLoadIdx = animLoadIdx + 1
    end

    -- Load sprayer vehicle animation states
    self._pendingSprayerAnimations = {}
    local sprayerAnimLoadIdx = 0
    while true do
        local base = string.format("slurryPipeSystem.sprayerAnimations.sprayerAnimation(%d)", sprayerAnimLoadIdx)
        if not xmlFile:hasProperty(base) then break end
        local entry = {
            x        = xmlFile:getFloat(base .. "#x", 0),
            y        = xmlFile:getFloat(base .. "#y", 0),
            z        = xmlFile:getFloat(base .. "#z", 0),
            animName = xmlFile:getString(base .. "#animName", ""),
            animTime = xmlFile:getFloat(base .. "#animTime", 0),
            applied  = false,
        }
        table.insert(self._pendingSprayerAnimations, entry)
        sprayerAnimLoadIdx = sprayerAnimLoadIdx + 1
    end

    xmlFile:delete()
end

-- [SPS MP 1.0.1.8] Apply a per-vehicle state change now if the vehicle is registered
-- on this machine, otherwise (client only) queue it until registerVehicle runs.
-- applyFn(entry, state) receives the SPS vehicle entry and its state table. Keep the
-- closure free of the event object (events are deleted after run()).
function SlurryPipeManager:applyOrDeferVehicleState(vehicle, tag, applyFn)
    if vehicle == nil or applyFn == nil then return false end
    local entry = self:getVehicleEntry(vehicle)
    if entry ~= nil and entry.state ~= nil then
        applyFn(entry, entry.state)
        return true
    end
    -- The server registers every vehicle before it can be referenced by an event,
    -- so an unknown vehicle there is a genuine miss (unregistered type): drop as before.
    if g_server ~= nil then return false end
    if self._pendingMPVehicleState == nil then self._pendingMPVehicleState = {} end
    table.insert(self._pendingMPVehicleState, { vehicle = vehicle, tag = tag, apply = applyFn })
    SlurryPipeManager.logMP(string.format("[SPS MP] %s QUEUED (vehicle not registered yet) pending=%d",
        tostring(tag), #self._pendingMPVehicleState))
    return false
end

function SlurryPipeManager:_tryResolveMPVehicleState()
    local q = self._pendingMPVehicleState
    if q == nil or #q == 0 then return end
    local kept = {}
    for _, e in ipairs(q) do
        local v = e.vehicle
        if v == nil or v.isDeleted == true then
            -- vehicle went away before registering: drop
        else
            local entry = self:getVehicleEntry(v)
            if entry ~= nil and entry.state ~= nil then
                e.apply(entry, entry.state)
                SlurryPipeManager.logMP(string.format("[SPS MP] _tryResolveMPVehicleState: %s RESOLVED for %s",
                    tostring(e.tag), tostring(v.configFileName)))
            else
                table.insert(kept, e)
            end
        end
    end
    self._pendingMPVehicleState = kept
end

function SlurryPipeManager:_tryResolveMPPending()
    if self._pendingMPConnections == nil then self._pendingMPConnections = {} end
    if self._pendingMPValves == nil then self._pendingMPValves = {} end
    if self._pendingMPChainBonds == nil then self._pendingMPChainBonds = {} end
    if self._pendingMPStoreCrust == nil then self._pendingMPStoreCrust = {} end
    if #self._pendingMPConnections == 0 and #self._pendingMPValves == 0
    and #self._pendingMPChainBonds == 0 and #self._pendingMPStoreCrust == 0 then return end

    self._mpResolving = true

    -- Connects first.
    local keptC = {}
    for _, e in ipairs(self._pendingMPConnections) do
        local cA = self:_findCouplingById(e.vehicleA, e.couplingIdA, false)
        if cA == nil then cA = self:_findCouplingById(e.vehicleA, e.couplingIdA, true) end
        local cB
        if e.targetType == SlurryPipeConnectEvent.TARGET_TYPE_VEHICLE then
            cB = self:_findCouplingById(e.targetObject, e.couplingIdB, false)
        else
            cB = self:_findCouplingById(e.targetObject, e.couplingIdB, true)
        end
        if cA ~= nil and cB ~= nil then
            if not cA.isConnected and not cB.isConnected then
                local ownerA = e.vehicleA or cA.placeable
                self:applyConnectCouplings(cA, cB, ownerA, e.targetObject)
            end
            SlurryPipeManager.logMP(string.format("[SPS MP] _tryResolveMPPending: connect RESOLVED idA=%s idB=%s",
                tostring(e.couplingIdA), tostring(e.couplingIdB)))
        else
            table.insert(keptC, e)   -- still waiting on a vehicle to register
        end
    end
    self._pendingMPConnections = keptC

    -- Chain-terminus bonds next: the tanker coupler and/or chain may have just
    -- registered. Resolve the same way applyChainConnect does, so the end bez is
    -- created. Done before valves so a valve on the chain terminus sees the bond.
    local keptCB = {}
    for _, e in ipairs(self._pendingMPChainBonds) do
        local vc = self:_findCouplingById(e.anchorObject, e.vehicleCouplingId, e.isPlaceable == true)
        local ch = self._chainsByNetId[e.chainNetId]
        local term = (ch ~= nil) and self:_resolveChainTerminus(ch, e.terminusSegIndex) or nil
        if vc ~= nil and ch ~= nil and term ~= nil then
            if not vc.isConnected and not term.isConnected then
                local owner = (not e.isPlaceable) and e.anchorObject or vc.placeable
                self:applyConnectCouplings(vc, term, owner, nil)
            end
            SlurryPipeManager.logMP(string.format("[SPS MP] _tryResolveMPPending: chain bond RESOLVED netId=%s seg=%s couplingId=%s",
                tostring(e.chainNetId), tostring(e.terminusSegIndex), tostring(e.vehicleCouplingId)))
        else
            table.insert(keptCB, e)   -- still waiting on tanker/chain to register
        end
    end
    self._pendingMPChainBonds = keptCB

    -- Store crust next: apply once the store placeable has registered on this client.
    local keptSC = {}
    for _, e in ipairs(self._pendingMPStoreCrust) do
        if self:applyStoreCrustState(e.placeable, e.solids, e.settle, true, e.storeIndex) then
            SlurryPipeManager.logMP("[SPS MP] _tryResolveMPPending: store crust RESOLVED")
        else
            table.insert(keptSC, e)   -- store still not registered
        end
    end
    self._pendingMPStoreCrust = keptSC

    -- Valves second (coupling now connected, so partner sync applies).
    -- IMPORTANT: resolve strictly against the valve's own owner. Passing nil to
    -- applyValveState lets its global placeable fallback grab ANY placeable coupling
    -- with a matching id (e.g. a baseTank's id=1), applying the valve to the wrong
    -- object and consuming the queue entry. So for a vehicle-owned valve we look the
    -- coupling up on that vehicle only and pass the coupling object (object-first).
    local keptV = {}
    for _, e in ipairs(self._pendingMPValves) do
        local resolved = false
        if e.vehicle ~= nil then
            local c = self:_findCouplingById(e.vehicle, e.couplingId, false)
            if c ~= nil then
                self:applyValveState(e.vehicle, e.couplingId, e.isOpen, c)
                resolved = true
            end
        else
            -- No vehicle owner (placeable/chain valve): defer to applyValveState's
            -- own scoped lookup (placeableOwner was pre-resolved at event time).
            if self:applyValveState(e.vehicle, e.couplingId, e.isOpen, nil) then
                resolved = true
            end
        end
        if resolved then
            SlurryPipeManager.logMP(string.format("[SPS MP] _tryResolveMPPending: valve RESOLVED couplingId=%s isOpen=%s",
                tostring(e.couplingId), tostring(e.isOpen)))
        else
            table.insert(keptV, e)
        end
    end
    self._pendingMPValves = keptV

    self._mpResolving = false
end

function SlurryPipeManager:tryResolvePendingConnections()
    -- [SPS MP] Drain client join-dump connect/valve events that were queued because
    -- their vehicles had not finished loading. Runs first so it benefits from the
    -- vehicle/placeable that just registered (this function is called at the end of
    -- registerVehicle/registerPlaceable).
    -- [SPS MP] Rebind any chain whose anchor owner has just registered (JIP race)
    -- BEFORE draining the bond/valve queues, so bonds in the same pass resolve
    -- against the rebuilt (anchored) chain instead of a copy about to be deleted.
    self:_tryResolveChainAnchorRebinds()
    self:_tryResolveMPPending()
    self:_tryResolveMPVehicleState()
    -- [SPS 1.0.1.8] Saved sprayer / liquid-lane hoses ride the same registration-driven retry.
    if self._tryResolveSavedSprayerConnects ~= nil then self:_tryResolveSavedSprayerConnects() end
    if self._tryResolveSavedLiquidLaneConnects ~= nil then self:_tryResolveSavedLiquidLaneConnects() end
    SlurryPipeManager.log("tryResolvePendingConnections: pendingConns=%d pendingChains=%d pendingDeployed=%d", #self.pendingConnections, #self.pendingChains, #self.pendingDeployedCouplings)
    if #self.pendingConnections == 0 and #self.pendingChains == 0 and #self.pendingDeployedCouplings == 0
    and #self.pendingPumpStates == 0
    and next(self._pendingCouplerAnims) == nil then return end

    local TOLERANCE_SQ = 0.1 * 0.1

    local function posMatchesCoupling(coupling, wx, wy, wz)
        if coupling.mountNode == nil then return false end
        local cx, cy, cz = getWorldTranslation(coupling.mountNode)
        local dx, dy, dz = cx - wx, cy - wy, cz - wz
        return (dx*dx + dy*dy + dz*dz) <= TOLERANCE_SQ
    end

    local function findCouplingAtPos(wx, wy, wz)
        for _, vEntry in ipairs(self.registeredVehicles) do
            for _, c in ipairs(vEntry.couplingEntries) do
                if posMatchesCoupling(c, wx, wy, wz) then return c, vEntry.vehicle, nil end
            end
        end
        for _, pEntry in ipairs(self.registeredPlaceables) do
            if pEntry.storeCouplings ~= nil then
                for _, sc in ipairs(pEntry.storeCouplings) do
                    if posMatchesCoupling(sc, wx, wy, wz) then return sc, nil, pEntry.placeable end
                end
            end
        end
        -- Also search chain terminus entries — chainStartCoupling (id=-2) lives here
        -- and is not in registeredVehicles or registeredPlaceables.
        for _, ct in ipairs(self.chainTerminusEntries) do
            if posMatchesCoupling(ct, wx, wy, wz) then return ct, nil, nil end
        end
        return nil, nil, nil
    end

    -- Resolve pending chains FIRST — must run before connections so that
    -- chainStartCoupling (id=-2) is in chainTerminusEntries before the
    -- bez pipe connection tries to find it by position.
    if #self.pendingChains > 0 then
        local resolvedChains = {}
        for _, chainData in ipairs(self.pendingChains) do
            local anchorCoupling = findCouplingAtPos(
                chainData.anchorX, chainData.anchorY, chainData.anchorZ)
            if anchorCoupling ~= nil then
                local chain = SPSPipeChain.new(anchorCoupling, self.modDirectory)
                chain:restoreFromSaveData(chainData)
                table.insert(self.pipeChains, chain)
                -- Link chain back to anchor coupling's chainActivatable
                if anchorCoupling.chainActivatable ~= nil then
                    anchorCoupling.chainActivatable.chain = chain
                end
                table.insert(resolvedChains, chainData)
            end
        end
        for _, r in ipairs(resolvedChains) do
            for i, p in ipairs(self.pendingChains) do
                if p == r then table.remove(self.pendingChains, i) break end
            end
        end
    end

    -- Resolve pending connections — chains are now restored so chainStartCoupling
    -- entries are present in chainTerminusEntries and findable by position.
    local resolved = {}
    for _, pending in ipairs(self.pendingConnections) do
        local cA, ownerAv, ownerAp = findCouplingAtPos(pending.ax, pending.ay, pending.az)
        local cB, ownerBv, ownerBp = findCouplingAtPos(pending.bx, pending.by, pending.bz)

        if cA ~= nil and cB ~= nil and not cA.isConnected and not cB.isConnected then
            local ownerA = ownerAv or ownerAp
            local ownerB = ownerBv or ownerBp
            -- Temporarily set currentPipeColor to saved colour so applyConnectCouplings picks it up
            local savedColor = self.currentPipeColor
            self.currentPipeColor = { r = pending.colorR or savedColor.r, g = pending.colorG or savedColor.g, b = pending.colorB or savedColor.b }
            self:applyConnectCouplings(cA, cB, ownerA, ownerB)
            self.currentPipeColor = savedColor
            -- Immediately snap connector/valve animations to saved state.
            -- Must run AFTER applyConnectCouplings (which calls play()) so we override it.
            self:_applyPendingCouplerAnimation(cA)
            self:_applyPendingCouplerAnimation(cB)
            if pending.valveOpen then
                self:applyValveState(ownerAv, cA.id, true, cA)
            end
            table.insert(resolved, pending)
        end
    end

    for _, r in ipairs(resolved) do
        for i, p in ipairs(self.pendingConnections) do
            if p == r then table.remove(self.pendingConnections, i) break end
        end
    end

    -- Resolve pending deployed couplings
    if #self.pendingDeployedCouplings > 0 then
        local resolved = {}
        local TOLERANCE_SQ = 0.1 * 0.1
        for _, pending in ipairs(self.pendingDeployedCouplings) do
            for _, pEntry in ipairs(self.registeredPlaceables) do
                for _, sc in ipairs(pEntry.storeCouplings) do
                    if sc.deployable and sc.id == pending.id and sc.mountNode ~= nil then
                        local cx, cy, cz = getWorldTranslation(sc.mountNode)
                        local dx = cx - pending.x
                        local dy = cy - pending.y
                        local dz = cz - pending.z
                        if dx*dx + dy*dy + dz*dz <= TOLERANCE_SQ then
                            self:applyCouplingDeployState(sc.placeable, sc.id, true)
                            table.insert(resolved, pending)
                        end
                    end
                end
            end
        end
        for _, r in ipairs(resolved) do
            for i, p in ipairs(self.pendingDeployedCouplings) do
                if p == r then table.remove(self.pendingDeployedCouplings, i) break end
            end
        end
    end

    -- Resolve pending pump directions: match each to a registered vehicle by
    -- nearest component position with the same configFileName, then restore
    -- state.direction. Vehicles are placed by Giants before SPS load, so the
    -- component position matches within a small margin.
    if #self.pendingPumpStates > 0 then
        local PUMP_TOL_SQ = 2.0 * 2.0
        local resolvedPumps = {}
        for _, pending in ipairs(self.pendingPumpStates) do
            local best, bestSq = nil, PUMP_TOL_SQ
            for _, vEntry in ipairs(self.registeredVehicles) do
                local veh = vEntry.vehicle
                if veh ~= nil and vEntry.state ~= nil
                and veh.components ~= nil and veh.components[1] ~= nil
                and (pending.config == nil or tostring(veh.configFileName) == pending.config) then
                    local cx, cy, cz = getWorldTranslation(veh.components[1].node)
                    local dx, dy, dz = cx - pending.x, cy - pending.y, cz - pending.z
                    local d2 = dx*dx + dy*dy + dz*dz
                    if d2 <= bestSq then best, bestSq = vEntry, d2 end
                end
            end
            if best ~= nil then
                best.state.direction = pending.direction
                if pending.valveOpen then best.state.valveOpen = true end
                -- [SPS 1.0.1.6] Snap the changeover lever to the restored
                -- direction (instant — no lever swing on savegame load).
                self:updateDirectionAnimation(best.vehicle, true)
                -- [SPS 1.0.2.0] valve set + walk-up animation controls: snap to the saved pose
                self:updateValveAnimations(best.vehicle, true)
                if pending.animControls ~= nil and best.vehicle.isClient and best.vehicle.setAnimationTime ~= nil then
                    for name, t in pending.animControls:gmatch("(%S+)=(%S+)") do
                        if best.vehicle.getAnimationExists ~= nil and best.vehicle:getAnimationExists(name) then
                            best.vehicle:setAnimationTime(name, math.clamp(tonumber(t) or 0, 0, 1), true)
                        end
                    end
                end
                SlurryPipeManager.log("tryResolvePendingConnections: restored pump direction=%d on %s",
                    pending.direction, tostring(best.vehicle and best.vehicle.configFileName))
                table.insert(resolvedPumps, pending)
            end
        end
        for _, r in ipairs(resolvedPumps) do
            for i, p in ipairs(self.pendingPumpStates) do
                if p == r then table.remove(self.pendingPumpStates, i) break end
            end
        end
    end

    -- Final pass: restore saved animation positions on any registered coupler
    -- that did not go through applyConnectCouplings this tick.
    if self._pendingCouplerAnims ~= nil then
        for _, vEntry in ipairs(self.registeredVehicles) do
            for _, c in ipairs(vEntry.couplingEntries) do self:_applyPendingCouplerAnimation(c) end
        end
        for _, pEntry in ipairs(self.registeredPlaceables) do
            for _, c in ipairs(pEntry.storeCouplings) do self:_applyPendingCouplerAnimation(c) end
        end
        for _, c in ipairs(self.chainTerminusEntries) do self:_applyPendingCouplerAnimation(c) end
    end
end

-- [SPS TRACE] node descriptor: id / name / world pos, nil-safe.
function SlurryPipeManager:_traceNode(label, node)
    if node == nil or node == 0 then
        return
    end
    if not entityExists(node) then
        return
    end
    local x, y, z = getWorldTranslation(node)
end

-- [SPS TRACE] coupling descriptor: id, owner, mount/in/out nodes, flags.
function SlurryPipeManager:_traceCoupling(label, c)
    local owner = "?"
    local v, p = self:_findCouplingOwner(c)
    if v ~= nil then owner = "vehicle:" .. tostring(v.configFileName)
    elseif p ~= nil then owner = "placeable:" .. tostring(p.configFileName)
    elseif c.isChainTerminus then owner = "chainTerminus"
    end
    self:_traceNode(label .. ".mountNode", c.mountNode)
    self:_traceNode(label .. ".inNode",    c.inNode)
    self:_traceNode(label .. ".outNode",   c.outNode)
end

-- ===========================================================================
-- [SPS MP] Late-join initial state sync
-- ---------------------------------------------------------------------------
-- Event replication only covers changes made while a client is connected. When
-- a client joins after the host has already built pipes / opened valves, the
-- server must replay the full current state to that one connection, or the
-- joiner sees no pipes, closed valves, and a phantom "connect" option.
-- ===========================================================================

-- MessageType.PLAYER_CREATED callback (server). player.connection is the joining
-- client's connection; the host's own local player is skipped.
-- PLAYER_CREATED is informational only; the actual dump is driven by scanning
-- g_server.clientConnections in update() (player.connection is not the same object
-- as the server's client connection, so we must use the canonical list).
function SlurryPipeManager:onPlayerJoined(player)
    if g_server == nil then return end
    SlurryPipeManager.logMP("[SPS MP] onPlayerJoined: a client joined (dump handled by connection scan)")
end

-- [SPS MP] Each tick, send the initial state dump to any client connection that
-- has become ready for events and hasn't been dumped yet. This uses the exact
-- list (g_server.clientConnections) and readiness flag (isReadyForEvents) that
-- Server:broadcastEvent uses, so timing matches normal event delivery.
function SlurryPipeManager:_processJoinDumps(dt)
    if g_server == nil or g_server.clientConnections == nil then return end
    if self._dumpedConnections == nil then self._dumpedConnections = {} end
    for streamId, connection in pairs(g_server.clientConnections) do
        if streamId ~= NetworkNode.LOCAL_STREAM_ID
        and connection ~= nil
        and connection.isReadyForEvents
        and not self._dumpedConnections[connection] then
            self._dumpedConnections[connection] = true
            SlurryPipeManager.logMP(string.format("[SPS MP] join dump: client streamId=%s ready, sending state", tostring(streamId)))
            self:sendFullStateToConnection(connection)
        end
    end
end

function SlurryPipeManager:sendFullStateToConnection(connection)
    if g_server == nil or connection == nil then return end
    self._dumpCounts = { direct = 0, chainBond = 0, valve = 0, pump = 0, flow = 0, deploy = 0, crust = 0,
                         agit = 0, fixedAgit = 0, blockage = 0, shear = 0, spreaderValve = 0, sprayerConnect = 0, phys = 0 }

    -- 1) Chain geometry (must arrive before bonds/valves that reference termini).
    local chainCount = 0
    for _, chain in ipairs(self.pipeChains) do
        -- [SPS MP] Chains restored from a savegame never went through the live-lay
        -- path, so chain.netId is nil and the whole chain (plus its terminus bonds,
        -- which key on chain.netId) is invisible to the join dump — a late joiner
        -- sees no saved pipes. Allocate a netId now so the chain becomes dumpable.
        if g_server ~= nil and chain.netId == nil and not chain.isRemoteLive and #chain.segments > 0 then
            chain.netId = self:_allocChainNetId()
            self._chainsByNetId[chain.netId] = chain
            SlurryPipeManager.logMP(string.format("[SPS MP] join dump: allocated netId=%s for restored chain (segs=%d)",
                tostring(chain.netId), #chain.segments))
        end
        if chain.netId ~= nil and not chain.isRemoteLive and #chain.segments > 0 then
            local payload = self:_serializeChain(chain)
            if payload ~= nil then
                local anchorObject, acid, isPl = self:_getChainAnchorDescriptor(chain)
                connection:sendEvent(SPSChainStateEvent.new(chain.netId, false, anchorObject, acid, isPl, payload))
                chainCount = chainCount + 1
            end
        end
    end

    -- 2) Chain-terminus bonds (anchor bez + tanker-to-chain).
    for _, ct in ipairs(self.chainTerminusEntries) do
        if ct.isConnected and ct.chain ~= nil and ct.chain.netId ~= nil then
            local ext = ct.connectedPartnerCoupling
            if ext ~= nil then
                local v, p = self:_findCouplingOwner(ext)
                local owner = v or p
                if owner ~= nil then
                    local role = self:_getChainTerminusRole(ct.chain, ct) or 0
                    connection:sendEvent(SPSChainConnectEvent.new(owner, v == nil, ext.id, ct.chain.netId, role, true))
                    self._dumpCounts.chainBond = self._dumpCounts.chainBond + 1
                end
            end
        end
    end

    -- 3) Direct coupler bonds (no chain terminus on either side), deduped per pair.
    local sentPairs = {}
    local function dumpDirect(coupling)
        if not coupling.isConnected then return end
        local partner = coupling.connectedPartnerCoupling
        if partner == nil then return end
        if coupling.isChainTerminus or partner.isChainTerminus then return end
        -- [SPS 1.0.1.8] a bond made by a chain of PHYSICAL pipes is re-derived by the client from the plugged ends
        -- (pass 3d -> applyPhysPipeConnect -> _physEvaluateChain); sending it here first would make the client refuse
        -- the plug ("coupling is busy")
        if coupling.physPipe ~= nil or partner.physPipe ~= nil then return end
        local key  = tostring(coupling) .. "|" .. tostring(partner)
        local rkey = tostring(partner) .. "|" .. tostring(coupling)
        if sentPairs[key] or sentPairs[rkey] then return end
        sentPairs[key] = true
        local vA, pA = self:_findCouplingOwner(coupling)
        local vB, pB = self:_findCouplingOwner(partner)
        local ownerA, ownerB = vA or pA, vB or pB
        if ownerA == nil or ownerB == nil then return end
        local targetType = (vB ~= nil) and SlurryPipeConnectEvent.TARGET_TYPE_VEHICLE
                                       or  SlurryPipeConnectEvent.TARGET_TYPE_PLACEABLE
        connection:sendEvent(SlurryPipeConnectEvent.new(ownerA, ownerB, targetType, coupling.id, partner.id))
        self._dumpCounts.direct = self._dumpCounts.direct + 1
    end
    for _, vEntry in ipairs(self.registeredVehicles) do
        for _, c in ipairs(vEntry.couplingEntries) do dumpDirect(c) end
    end
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.storeCouplings ~= nil then
            for _, sc in ipairs(pEntry.storeCouplings) do dumpDirect(sc) end
        end
    end

    -- 3a) [SPS 1.0.1.8] PHYSICAL pipes (SPSM_PhysPipes) + the SPS Docking Station on a vehicle frame. A late joiner
    -- gets the pipes' bodies from the vanilla vehicle sync but none of their state, so: every stowed pipe, then every
    -- pipe-to-pipe join (once per pair), then every plugged end - in that order the client's chain evaluation sees all
    -- joins when the last end of a chain lands and re-derives the flow bond itself (pass 3 skips those bonds). Runs
    -- before the valve / pump / lane passes that address the bonds. The docking station holder entries last.
    if self.physPipes ~= nil and SPSHoseItem ~= nil then
        local function alive(pp) return pp ~= nil and not pp.isDeleted and pp.spsGetEnd ~= nil end
        local sentJoins = {}
        if SPSPhysPipeStowEvent ~= nil then
            for pipe in pairs(self.physPipes) do
                if alive(pipe) and pipe.spsIsStowed ~= nil and pipe:spsIsStowed() then
                    local spec = pipe[SPSHoseItem.SPEC_NAME]
                    local st = spec ~= nil and spec.stow or nil
                    if st ~= nil and st.vehicle ~= nil and not st.vehicle.isDeleted then
                        connection:sendEvent(SPSPhysPipeStowEvent.new(pipe, st.vehicle, st.holderId or 1, st.slotName or "", true))
                        self._dumpCounts.phys = self._dumpCounts.phys + 1
                    end
                end
            end
        end
        if SPSPhysPipeJoinEvent ~= nil then
            for pipe in pairs(self.physPipes) do
                if alive(pipe) then
                    for idx = 1, 2 do
                        local e = pipe:spsGetEnd(idx)
                        local j = e ~= nil and e.joinedTo or nil
                        if j ~= nil and alive(j.pipe) and j.idx ~= nil then
                            local k1 = tostring(pipe) .. ":" .. idx .. "|" .. tostring(j.pipe) .. ":" .. j.idx
                            local k2 = tostring(j.pipe) .. ":" .. j.idx .. "|" .. tostring(pipe) .. ":" .. idx
                            if not sentJoins[k1] and not sentJoins[k2] then
                                sentJoins[k1] = true
                                connection:sendEvent(SPSPhysPipeJoinEvent.new(pipe, idx, j.pipe, j.idx))
                                self._dumpCounts.phys = self._dumpCounts.phys + 1
                            end
                        end
                    end
                end
            end
        end
        if SPSPhysPipeConnectEvent ~= nil then
            for pipe in pairs(self.physPipes) do
                if alive(pipe) then
                    for idx = 1, 2 do
                        local e = pipe:spsGetEnd(idx)
                        if e ~= nil and e.coupling ~= nil and e.object ~= nil and not e.object.isDeleted and e.couplingId ~= nil then
                            connection:sendEvent(SPSPhysPipeConnectEvent.new(pipe, idx, e.object, e.isPlaceable == true, e.couplingId, e.coupling.isLiquidLane == true, e.coupling.isSprayerCoupling == true))   -- [SPS 1.0.2.0] + sprayer system
                            self._dumpCounts.phys = self._dumpCounts.phys + 1
                        end
                    end
                end
            end
        end
        -- [SPS 1.0.2.2 IC] hand clamps that are shut (after the plugged ends: a shut clamp completes the chain)
        if SPSCouplerClampEvent ~= nil then
            for _, vEntry in ipairs(self.registeredVehicles) do
                for _, c in ipairs(vEntry.couplingEntries or {}) do
                    if c.clampClosed == true then
                        connection:sendEvent(SPSCouplerClampEvent.new(vEntry.vehicle, c.id, true))
                    end
                end
            end
            -- [SPS 1.0.2.3] ...and those on a placeable's own couplers
            for _, pEntry in ipairs(self.registeredPlaceables or {}) do
                for _, c in ipairs(pEntry.storeCouplings or {}) do
                    if c.clampClosed == true and pEntry.placeable ~= nil and not pEntry.placeable.isDeleted then
                        connection:sendEvent(SPSCouplerClampEvent.new(pEntry.placeable, c.id, true))
                    end
                end
            end
        end
    end
    if SPSDsStowEvent ~= nil then
        for _, dh in ipairs(self.dsHolderEntries or {}) do
            if dh.station ~= nil and not dh.station.isDeleted and dh.vehicle ~= nil and not dh.vehicle.isDeleted then
                connection:sendEvent(SPSDsStowEvent.new(dh.station, dh.vehicle, dh.id, true))
                self._dumpCounts.phys = self._dumpCounts.phys + 1
            end
        end
    end

    -- 3b) Deployed placeable couplings. Deployable couplers register stowed
    -- (isDeployed = not deployable), so a late joiner builds them hidden and
    -- removeFromPhysics. The live SPSCouplingDeployEvent only fires on toggle, so
    -- without this pass a joiner never sees a coupler that was deployed before they
    -- connected — they cannot see it or connect a pipe to it. Re-send the current
    -- deploy state so applyCouplingDeployState runs on the joiner (visibility +
    -- addToPhysics + undeployedVisibleNodes). Must precede the bond/valve passes so
    -- the mount node is live before anything references it.
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.storeCouplings ~= nil then
            for _, sc in ipairs(pEntry.storeCouplings) do
                if sc.deployable and sc.isDeployed then
                    connection:sendEvent(SPSCouplingDeployEvent.new(pEntry.placeable, sc.id, true))
                    self._dumpCounts.deploy = self._dumpCounts.deploy + 1
                end
            end
        end
    end

    -- 3c) Store crust/thickness. Raise the crust plane and show crust foliage on the
    -- joiner for any store that has aged. Uses the same one-way SPSStoreCrustEvent the
    -- live change-detection pass uses.
    -- [SPS 1.0.0.9.31] One dump per store, carrying the same 1-based index the live
    -- pass sends, so a joiner rebuilds every lagoon on a multi-store placeable rather
    -- than only its primary. Single-store placeables dump index 1 exactly as before.
    for _, pEntry in ipairs(self.registeredPlaceables) do
        for i, se in ipairs(self:getStoreSources(pEntry)) do
            if se.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE
            and ((se.settle or 0) > 0 or (se.solids or 0) > 0) then
                connection:sendEvent(SPSStoreCrustEvent.new(pEntry.placeable, se.solids or 0, se.settle or 0, i))
                self._dumpCounts.crust = self._dumpCounts.crust + 1
            end
        end
    end

    -- [SPS 1.0.0.9.31] Channel-gated snapshot of every store's level/solids/settle at
    -- the moment of the join dump, so a joiner's view can be diffed against the
    -- server's if a lagoon comes up wrong. Silent unless SPSM_Stores is on.
    if self.logStoreMPState ~= nil then
        self:logStoreMPState("JIP-dump")
    end

    -- 4) Open valves (vehicle couplers, placeable store couplers, chain termini).
    local function dumpValve(coupling, vehicle)
        if coupling.isConnected and coupling.valveOpen then
            connection:sendEvent(SlurryValveStateEvent.new(vehicle, coupling, true))
            self._dumpCounts.valve = self._dumpCounts.valve + 1
        end
    end
    for _, vEntry in ipairs(self.registeredVehicles) do
        for _, c in ipairs(vEntry.couplingEntries) do dumpValve(c, vEntry.vehicle) end
    end
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.storeCouplings ~= nil then
            for _, sc in ipairs(pEntry.storeCouplings) do dumpValve(sc, nil) end
        end
    end
    for _, ct in ipairs(self.chainTerminusEntries) do
        if ct.isConnected and ct.valveOpen then
            local v = self:_findCouplingOwner(ct)
            connection:sendEvent(SlurryValveStateEvent.new(v, ct, true))
            self._dumpCounts.valve = self._dumpCounts.valve + 1
        end
    end

    -- 5) Pump / hydraulic flow valve / direction per vehicle.
    for _, vEntry in ipairs(self.registeredVehicles) do
        local state = vEntry.state
        if state ~= nil then
            if state.pumpRunning then
                connection:sendEvent(SPSSelfPumpStateEvent.new(vEntry.vehicle, true))
                self._dumpCounts.pump = self._dumpCounts.pump + 1
            end
            if state.valveOpen then
                connection:sendEvent(SlurryFlowStateEvent.new(vEntry.vehicle, true))
                self._dumpCounts.flow = self._dumpCounts.flow + 1
            end
            if state.direction == SPS_DIRECTION_DISCHARGE then
                connection:sendEvent(SlurryFlowDirectionEvent.new(vEntry.vehicle, state.direction))
            end
            -- [SPS MP] Current stored pressure, so a late joiner sees a held value
            -- immediately (the live broadcast only fires when pressure changes).
            if state.pressure ~= nil and math.abs(state.pressure) > 0.001
               and SPSPressureStateEvent ~= nil then
                connection:sendEvent(SPSPressureStateEvent.new(vEntry.vehicle, state.pressure))
            end
            -- [SPS 1.0.2.0 B2] Held HVP line pressures per path, so a late joiner's outer gauges read them at once
            -- (the live broadcast only fires on change). Closes spec Q4.
            if SPSLinePressureEvent ~= nil and self.usesLinePressure ~= nil and self:usesLinePressure(vEntry) then
                for _, c in ipairs(vEntry.couplingEntries or {}) do
                    if c.linePressure ~= nil and math.abs(c.linePressure) > 0.001 then
                        connection:sendEvent(SPSLinePressureEvent.new(vEntry.vehicle, SlurryPipeManager.LINE_PART_COUPLING, c.id, c.linePressure))
                    end
                end
                for _, a in ipairs(vEntry.armEntries or {}) do
                    if a.linePressure ~= nil and math.abs(a.linePressure) > 0.001 then
                        connection:sendEvent(SPSLinePressureEvent.new(vEntry.vehicle, SlurryPipeManager.LINE_PART_ARM, a.id, a.linePressure))
                    end
                end
            end
        end
    end

    -- 6) Mobile agitator running, spreader valve open, and shear-bolt snapped —
    -- per-vehicle runtime state. All broadcast live on change but were never
    -- re-sent on join, so a late joiner saw a stopped agitator, a closed spreader
    -- valve, and an intact bolt regardless of the real state.
    for _, vEntry in ipairs(self.registeredVehicles) do
        if vEntry.agitatorIsActive == true and SlurryAgitatorEvent ~= nil then
            connection:sendEvent(SlurryAgitatorEvent.new(vEntry.vehicle, true))
            self._dumpCounts.agit = self._dumpCounts.agit + 1
        end
        local state = vEntry.state
        if state ~= nil then
            if state.spreaderValveOpen == true and SPSSpreaderValveEvent ~= nil then
                connection:sendEvent(SPSSpreaderValveEvent.new(vEntry.vehicle, true))
                self._dumpCounts.spreaderValve = self._dumpCounts.spreaderValve + 1
            end
            if state.shearSnapped == true and SPSShearBoltEvent ~= nil then
                connection:sendEvent(SPSShearBoltEvent.new(vEntry.vehicle, true))
                self._dumpCounts.shear = self._dumpCounts.shear + 1
            end
        end
    end

    -- 7) Blockage per node. blockageEntries hold the authoritative blocked flag;
    -- addressing is by the same node index the live event uses (getBlockageNodeIndex),
    -- applied on the joiner via applyBlockageByIndex.
    for _, vEntry in ipairs(self.registeredVehicles) do
        if vEntry.blockageEntries ~= nil and SPSBlockageEvent ~= nil then
            for _, b in ipairs(vEntry.blockageEntries) do
                if b.blocked == true then
                    local idx = self:getBlockageNodeIndex(vEntry.vehicle, b)
                    if idx ~= nil then
                        connection:sendEvent(SPSBlockageEvent.new(vEntry.vehicle, idx, true))
                        self._dumpCounts.blockage = self._dumpCounts.blockage + 1
                    end
                end
            end
        end
    end

    -- 8) Fixed (placeable) agitator: connected tractor + running/engaged state. The
    -- STATE request (reqType 2) is what SPSFixedAgitator.applyState consumes on a peer;
    -- send it to the joiner for any fixed agitator that currently has a tractor bound.
    if SPSFixedAgitatorEvent ~= nil and SPSFixedAgitatorEvent.STATE ~= nil then
        for _, pEntry in ipairs(self.registeredPlaceables) do
            local fa = pEntry.fixedAgitator
            if fa ~= nil and fa.connectedVehicle ~= nil then
                connection:sendEvent(SPSFixedAgitatorEvent.new(
                    SPSFixedAgitatorEvent.STATE, pEntry.placeable, fa.connectedVehicle,
                    false, fa.running == true, fa.ptoEngaged == true))
                self._dumpCounts.fixedAgit = self._dumpCounts.fixedAgit + 1
            end
        end
    end

    -- 9) Active sprayer pipe connections (sprayer <-> IBC). Re-sent so a late joiner
    -- draws existing sprayer pipes; applySprayerConnectById queues + retries if the IBC
    -- has not registered on the joiner yet.
    if self.activeSprayerPipes ~= nil and SPSSprayerConnectEvent ~= nil then
        for _, p in pairs(self.activeSprayerPipes) do
            local cA, cB = p.couplingA, p.couplingB
            -- [SPS 1.0.1.8] Bridged (liquid-lane) hoses are re-sent by sendLiquidLaneJoinState.
            if cA ~= nil and cB ~= nil and not cA.isLiquidLaneBridge and not cB.isLiquidLaneBridge then
                local ownerA = cA.object or cA.placeable
                local ownerB = cB.object or cB.placeable
                if ownerA ~= nil and ownerB ~= nil then
                    connection:sendEvent(SPSSprayerConnectEvent.new(ownerA, cA.id, ownerB, cB.id))
                    self._dumpCounts.sprayerConnect = self._dumpCounts.sprayerConnect + 1
                end
            end
        end
    end

    -- 10) [SPS MP] Sprayer runtime state (pump / valve / direction). The connect
    -- pass above only re-draws the pipes; without this a joiner saw a running
    -- sprayer's pump/valve as off until someone re-toggled it.
    if self.registeredSprayerVehicles ~= nil then
        for _, sEntry in ipairs(self.registeredSprayerVehicles) do
            local st = sEntry.state
            if st ~= nil and sEntry.object ~= nil and not sEntry.isLiquidLaneBridge then
                if st.pumpRunning == true and SPSSprayerPumpStateEvent ~= nil then
                    connection:sendEvent(SPSSprayerPumpStateEvent.new(sEntry.object, true))
                end
                if st.valveOpen == true and SPSSprayerValveStateEvent ~= nil then
                    connection:sendEvent(SPSSprayerValveStateEvent.new(sEntry.object, true))
                end
                if st.direction ~= nil and SPSSprayerDirectionEvent ~= nil then
                    connection:sendEvent(SPSSprayerDirectionEvent.new(sEntry.object, st.direction))
                end
            end
        end
    end

    -- 11) [SPS 1.0.0.9.5] Dynamic sprayer compartment locks, so a late joiner's
    -- capacity recompute matches the server (levels arrive via the Storage
    -- object's own streams).
    if SPSSprayerCompartmentEvent ~= nil then
        for _, pEntry in ipairs(self.registeredSprayerPlaceables) do
            for _, sc in ipairs(pEntry.dynCouplers or {}) do
                if sc.dynFillType ~= nil then
                    -- [SPS 1.0.1.8] compartment identity = (couplerId, tankId or 0)
                    local cId, tId = self:_sprayerCompKey(sc)
                    connection:sendEvent(SPSSprayerCompartmentEvent.new(pEntry.object, cId, sc.dynFillType, sc.dynLevel or 0, tId))
                end
            end
        end
    end
    -- 11b) [SPS 1.0.1.8] Selected tank of every multi-tank sprayer coupler, so a
    -- late joiner's switch prompt and routing match the server. Sent BEFORE the
    -- buying-station state below and after the compartments above; order between
    -- selection and compartment state does not matter (independent fields).
    if SPSSprayerTankSelectEvent ~= nil then
        for _, pEntry in ipairs(self.registeredSprayerPlaceables) do
            for _, sc in ipairs(pEntry.couplings or {}) do
                if sc.tanks ~= nil and #sc.tanks > 0 then
                    connection:sendEvent(SPSSprayerTankSelectEvent.new(
                        SPSSprayerTankSelectEvent.STATE, pEntry.object, sc.id, sc.selectedTank or 1))
                end
            end
        end
    end

    -- 11c) [SPS 1.0.1.8] Farm liquid-lane hoses (animal water / milk) + open valves.
    if self.sendLiquidLaneJoinState ~= nil then
        self:sendLiquidLaneJoinState(connection)
    end

    -- 12) [SPS 1.0.0.9.27] Buying-station selected sold type, so a late joiner's
    -- switch prompt (and any fill it watches) shows the live selection instead
    -- of the config default. Sent whenever the station is switchable.
    if SPSBuyStationEvent ~= nil then
        for _, pEntry in ipairs(self.registeredPlaceables) do
            local se = pEntry.sourceEntry
            if se ~= nil and se.type == SPS_SOURCE_TYPE_BUYING_STATION
            and se.fillTypes ~= nil and #se.fillTypes > 1 then
                local name = g_fillTypeManager:getFillTypeNameByIndex(se.fillType)
                if name ~= nil then
                    connection:sendEvent(SPSBuyStationEvent.new(
                        SPSBuyStationEvent.STATE, pEntry.placeable, name))
                end
            end
        end
        -- [SPS 1.0.1.2] Sprayer buying stations (systemId=1) — same contract:
        -- a late joiner's switch prompt shows the live selection, not the
        -- config default.
        for _, sEntry in ipairs(self.registeredSprayerPlaceables or {}) do
            local se = sEntry.sourceEntry
            if se ~= nil and se.type == SPS_SOURCE_TYPE_BUYING_STATION
            and se.fillTypes ~= nil and #se.fillTypes > 1 then
                local name = g_fillTypeManager:getFillTypeNameByIndex(se.fillType)
                if name ~= nil then
                    connection:sendEvent(SPSBuyStationEvent.new(
                        SPSBuyStationEvent.STATE, sEntry.object, name, 1))
                end
            end
        end
    end

    -- 13) [SPS 1.0.0.9.30] Gameplay settings (realism / sub-features / shear
    -- bolt / IBC persist), so a late joiner's manager and settings menu show
    -- the live server values instead of the defaults.
    if SPSSettingsSyncEvent ~= nil and SPSSettingsSyncEvent.sendCurrent ~= nil then
        SPSSettingsSyncEvent.sendCurrent(connection)
    end
    -- 13b) [SPS 1.0.2.0] Leak puddles currently on the ground (visual only, server list).
    if SPSSpill ~= nil and SPSSpill.sendAllTo ~= nil then
        SPSSpill.sendAllTo(connection)
    end
    -- 13c) [SPS CHEM 2026-11-05] Sprayer chem books (concentrate / water) for the chem HUD.
    if SPSChemMix ~= nil and SPSChemMix.sendAllTo ~= nil then
        SPSChemMix.sendAllTo(connection)
    end
    -- 13d) [SPS 2026-11-06] fill / pipe sounds that are playing right now
    if SPSFillSound ~= nil and SPSFillSound.sendAllTo ~= nil then
        SPSFillSound.sendAllTo(connection)
    end
    -- 13e) [SPS CHEM 2026-11-07] washout station valves (clean water in / dirty water out) for the handle + the panel
    if SPSChemWashout ~= nil and SPSChemWashout.sendStationsTo ~= nil then
        SPSChemWashout.sendStationsTo(connection)
    end

    -- 14) [SPS 1.0.1.8] Player-drawn water courses (the host's per-map file). A joined client
    -- never reads its own file, so without this pass it has no drawn water at all: no fill-arm
    -- water, no "open valve" prompt for a physical pipe whose free end lies in a drawn course.
    if SPSWaterCourseEvent ~= nil and SPSWaterCourses ~= nil then
        for _, id in ipairs(SPSWaterCourses.order) do
            local c = SPSWaterCourses.courses[id]
            if c ~= nil then
                connection:sendEvent(SPSWaterCourseEvent.newAdd(c))
                self._dumpCounts.waterCourse = (self._dumpCounts.waterCourse or 0) + 1
            end
        end
    end

    local d = self._dumpCounts
    SlurryPipeManager.logMP(string.format("[SPS MP] sendFullStateToConnection: chains=%d chainBonds=%d directBonds=%d deploy=%d crust=%d valves=%d pump=%d flow=%d agit=%d fixedAgit=%d blockage=%d shear=%d spreaderValve=%d sprayerConnect=%d phys=%d waterCourses=%d",
        chainCount, d.chainBond, d.direct, d.deploy, d.crust, d.valve, d.pump, d.flow,
        d.agit, d.fixedAgit, d.blockage, d.shear, d.spreaderValve, d.sprayerConnect, d.phys or 0, d.waterCourse or 0))
end


-- ---------------------------------------------------------------------------
-- State queries
-- ---------------------------------------------------------------------------
function SlurryPipeManager:hasValidConnection(vehicle)
    SlurryPipeManager.log("hasValidConnection: %s", tostring(vehicle and vehicle.configFileName))
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then
            for _, arm in ipairs(entry.armEntries) do
                if arm.isConnected then return true end
            end
            for _, c in ipairs(entry.couplingEntries) do
                if c.isConnected and c.valveOpen then return true end
            end
            return false
        end
    end
    return false
end

function SlurryPipeManager:isRegistered(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then return true end
    end
    return false
end

function SlurryPipeManager:getVehicleState(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then return entry.state end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- [SPS AI GATE] — vanilla AI worker / Courseplay / AutoDrive support
--
-- While ANY AI drives a vehicle chain, SPS must fully stand down and let the
-- vanilla trigger system run: no pipes, no fill arms, no pressure, no shear
-- bolt, no thickness scaling, no blockages. Detection is a single source-
-- verified check (SlurryPipeSystemOverride.isAIControlled — root
-- getIsAIActive(), which covers the vanilla helper, Courseplay AND AutoDrive,
-- see that function's header). Every overwritten function in
-- ManureBarrelOverride early-outs to superFunc on that check, and the per-tick
-- edge detector below handles the player<->AI TRANSITIONS:
--
--   player -> AI : neutralise live SPS state (pump off, all valves closed,
--                  synced via existing SPS events), then re-raise
--                  onRootVehicleChanged on the whole chain so
--                  TurnOnVehicle:onRootVehicleChanged registers its AI
--                  controlledAction — its original registration at attach time
--                  was blocked by the SPS getCanToggleTurnedOn override, and
--                  AIJobVehicle:aiJobStarted does NOT re-raise the event itself
--                  (verified against vanilla source). Without this the helper
--                  can never turn the implement on and sits in the field.
--   AI -> player : re-raise onRootVehicleChanged again; getCanToggleTurnedOn
--                  now blocks again, so TurnOnVehicle's else-branch removes the
--                  controlledAction and full SPS control returns to the player.
--
-- Per-tick edge detection (instead of MessageType.AI_VEHICLE_STATE_CHANGE) is
-- deliberate: pure AutoDrive driving never starts a Giants AI job, so it never
-- publishes that message — but it DOES flip getIsAIActive (AD overwrites it).
-- The edge detector covers all three uniformly, on server and clients.
-- ---------------------------------------------------------------------------
function SlurryPipeManager:isAIControlled(vehicle)
    return SlurryPipeSystemOverride ~= nil
       and SlurryPipeSystemOverride.isAIControlled ~= nil
       and SlurryPipeSystemOverride.isAIControlled(vehicle)
end

-- Root + every attached implement of the vehicle's chain.
function SlurryPipeManager:getAIGateChain(vehicle)
    local chain = {}
    if vehicle == nil then return chain end
    local root = vehicle.getRootVehicle ~= nil and vehicle:getRootVehicle() or vehicle
    if root == nil then return chain end
    if root.getChildVehicles ~= nil then
        for _, v in ipairs(root:getChildVehicles()) do
            chain[#chain + 1] = v
        end
    end
    local hasRoot = false
    for _, v in ipairs(chain) do
        if v == root then hasRoot = true; break end
    end
    if not hasRoot then chain[#chain + 1] = root end
    return chain
end

-- Per-tick transition detector. Cheap: registeredVehicles is a small list and
-- isAIControlled is a couple of field reads.
function SlurryPipeManager:updateAIGate(dt)
    for _, vEntry in ipairs(self.registeredVehicles) do
        local v = vEntry.vehicle
        if v ~= nil then
            local aiNow = self:isAIControlled(v)
            if aiNow ~= (vEntry.aiGateActive == true) then
                vEntry.aiGateActive = aiNow
                self:onAIGateChanged(v, vEntry, aiNow)
            end
        end
    end
end

function SlurryPipeManager:onAIGateChanged(vehicle, vEntry, aiNow)
    SlurryPipeManager.log("onAIGateChanged: %s aiNow=%s", tostring(vehicle and vehicle.configFileName), tostring(aiNow))

    -- Vanilla FillTrigger: SPS disables it at registration so the player must use
    -- the pipe/arm system to load. AI workers (vanilla / Courseplay / AutoDrive)
    -- have no pipe and load the vanilla way — at a store's fill trigger — so the
    -- trigger must be live while AI drives. Restore the SPS-disabled state when the
    -- player takes back over. Toggled on server and client (the trigger gate is a
    -- local field; AI fill runs server-side, the activation check reads isEnabled).
    if vehicle.spec_fillTriggerVehicle ~= nil
       and vehicle.spec_fillTriggerVehicle.fillTrigger ~= nil then
        -- [SPS MIXED INTEROP] Stay enabled regardless of AI. The init.lua FillTrigger
        -- hook gates per-fillable (SPS blocked, non-SPS + AI allowed), so the trigger
        -- must remain live for a non-SPS player to load from this vessel — not only
        -- while an AI worker is driving.
        vehicle.spec_fillTriggerVehicle.fillTrigger.isEnabled = true
    end

    if aiNow and g_server ~= nil then
        -- Neutralise live SPS state so vanilla starts from a clean slate.
        -- All three setters mirror the player toggle paths exactly (state on the
        -- server + existing SPS event broadcast for MP sync).
        local state = vEntry.state
        if state ~= nil then
            if state.valveOpen == true then
                state.valveOpen = false
                SlurryFlowStateEvent.sendEvent(vehicle, false)
            end
            if state.spreaderValveOpen == true then
                state.spreaderValveOpen = false
                SPSSpreaderValveEvent.sendEvent(vehicle, false)
                self:updateSpreaderValveAnimation(vehicle, false)
            end
            if state.pumpRunning == true then
                state.pumpRunning = false
                SPSSelfPumpStateEvent.sendEvent(vehicle, false)
            end
        end
        -- Non-spreader pumps run on the vanilla turn-on flag — clear it. The
        -- setIsTurnedOn override passes straight through to vanilla now that
        -- the vehicle is AI-controlled, and the AI turns implements on itself
        -- afterwards through its own controlledAction.
        if vehicle.getIsTurnedOn ~= nil and vehicle:getIsTurnedOn()
           and vehicle.setIsTurnedOn ~= nil then
            vehicle:setIsTurnedOn(false)
        end
        self:updateActionEventTexts(vehicle)
    end

    -- Both directions, server AND client: re-evaluate TurnOnVehicle's AI
    -- controlledAction registration across the whole chain, now that
    -- getCanToggleTurnedOn answers differently for it. The vanilla handler is
    -- idempotent (updateParent when already registered / remove when no longer
    -- allowed), so re-raising is safe for every other listener too — this is
    -- the same event raised on every attach/detach.
    for _, v in ipairs(self:getAIGateChain(vehicle)) do
        if v.rootVehicle ~= nil then
            SpecializationUtil.raiseEvent(v, "onRootVehicleChanged", v.rootVehicle)
        end
    end
end

function SlurryPipeManager:getVehicleEntry(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then return entry end
    end
    return nil
end

-- True for a vehicle registered ONLY for blockage nodes (a dribble bar), as opposed to
-- a slurry tanker. Such a vehicle must not receive the SPS control action events or be
-- treated as a controller — its tanker drives it.
function SlurryPipeManager:isSpreaderImplement(vehicle)
    local entry = self:getVehicleEntry(vehicle)
    return entry ~= nil and entry.isSpreaderImplement == true
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.0.9.27] Buying-station sold-type switch (single switchable coupler)
-- ---------------------------------------------------------------------------
-- Returns pEntry, sourceEntry for a registered buying-station placeable.
function SlurryPipeManager:getBuyStationEntry(placeable)
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.placeable == placeable then
            local se = pEntry.sourceEntry
            if se ~= nil and se.type == SPS_SOURCE_TYPE_BUYING_STATION then
                return pEntry, se
            end
            return nil, nil
        end
    end
    return nil, nil
end

-- [SPS 1.0.1.2] Buying-station entry lookup per system: systemId 0 = slurry
-- (registeredPlaceables), 1 = sprayer (registeredSprayerPlaceables, entry
-- built in SPSM_Sprayers.registerSprayerPlaceable). nil defaults to slurry so
-- every existing caller is unchanged.
function SlurryPipeManager:_getBuyStationEntryForSystem(placeable, systemId)
    if systemId == 1 then
        if self.getSprayerBuyStationEntry ~= nil then
            return self:getSprayerBuyStationEntry(placeable)
        end
        return nil, nil
    end
    return self:getBuyStationEntry(placeable)
end

-- Walk-up request: cycle to the next sold type in the config-declared order.
-- On the server this applies immediately (and broadcasts STATE); on a client
-- it sends SPSBuyStationEvent.REQ_SETTYPE and waits for the STATE broadcast.
-- [SPS 1.0.1.2] systemId selects the slurry (0/nil) or sprayer (1) station on
-- this placeable; backwards=true cycles the config-declared order in reverse
-- (Shift held at the switch node — SPSBuyStationActivatable).
function SlurryPipeManager:requestBuyStationTypeToggle(placeable, systemId, backwards)
    local _, se = self:_getBuyStationEntryForSystem(placeable, systemId)
    if se == nil or se.fillTypes == nil or #se.fillTypes < 2 then return end
    local curIdx = 1
    for i, ft in ipairs(se.fillTypes) do
        if ft == se.fillType then curIdx = i break end
    end
    local n = #se.fillTypes
    local nextFt
    if backwards == true then
        nextFt = se.fillTypes[((curIdx - 2) % n) + 1]
    else
        nextFt = se.fillTypes[(curIdx % n) + 1]
    end
    if g_server ~= nil then
        self:applyBuyStationType(placeable, nextFt, true, systemId)
    elseif SPSBuyStationEvent ~= nil then
        local name = g_fillTypeManager:getFillTypeNameByIndex(nextFt)
        if name ~= nil then
            SPSBuyStationEvent.sendTypeRequest(placeable, name, systemId)
        end
    end
end

-- [SPS 1.0.0.9.28] Does this buy-station sourceEntry sell the given type?
-- Sold if the vanilla station provides it (getIsFillTypeSupported) OR it is an
-- SPS-extra type declared in the bundled config. Returns sold, isExtra —
-- isExtra=true routes the purchase through the SPS-side path in
-- transferFillFromBuyingStation (the vanilla path would crash on undeclared
-- types, see getEffectiveFillTypePrice).
function SlurryPipeManager:buyStationSellsFillType(se, fillTypeIndex)
    if se == nil or fillTypeIndex == nil then return false, false end
    if se.extraPriceScales ~= nil and se.extraPriceScales[fillTypeIndex] ~= nil then
        return true, true
    end
    if se.station ~= nil and se.station.getIsFillTypeSupported ~= nil
    and se.station:getIsFillTypeSupported(fillTypeIndex) then
        return true, false
    end
    return false, false
end

-- Sets the selected sold type. Validated against the config-declared cycle
-- AND the station's sold set (vanilla-provided OR SPS-extra), so a
-- stale/forged event can never select a type the station does not sell.
-- broadcast=true only on the server after a local apply
-- (SPSBuyStationEvent.sendState); clients applying a STATE broadcast pass
-- false.
function SlurryPipeManager:applyBuyStationType(placeable, fillTypeIndex, broadcast, systemId)
    local _, se = self:_getBuyStationEntryForSystem(placeable, systemId)
    if se == nil or fillTypeIndex == nil then return end
    local inCycle = false
    for _, ft in ipairs(se.fillTypes or {}) do
        if ft == fillTypeIndex then inCycle = true break end
    end
    if not inCycle then return end
    if not self:buyStationSellsFillType(se, fillTypeIndex) then
        SlurryPipeManager.log("applyBuyStationType: station does not sell fillType=%s — ignored",
            tostring(g_fillTypeManager:getFillTypeNameByIndex(fillTypeIndex)))
        return
    end
    -- [SPS 1.0.1.3] Sprayer station held-type lock: while a PART-FULL sprayer
    -- is connected, the station is dedicated to its held liquid — a switch to
    -- anything else is refused (server-validated, so stale/forged client
    -- events cannot bypass it). The connect-time auto-switch passes because
    -- it requests exactly the held type.
    if systemId == 1 and self.getSprayerBuyStationHeldType ~= nil then
        local held = self:getSprayerBuyStationHeldType(placeable)
        if held ~= nil and held ~= fillTypeIndex then
            SlurryPipeManager.log("applyBuyStationType: connected sprayer holds %s — switch to %s refused",
                tostring(g_fillTypeManager:getFillTypeNameByIndex(held)),
                tostring(g_fillTypeManager:getFillTypeNameByIndex(fillTypeIndex)))
            return
        end
    end
    se.fillType = fillTypeIndex
    SlurryPipeManager.log("applyBuyStationType: %s [system=%s] -> %s",
        tostring(placeable.configFileName), tostring(systemId or 0),
        tostring(g_fillTypeManager:getFillTypeNameByIndex(fillTypeIndex)))
    if broadcast == true and g_server ~= nil and SPSBuyStationEvent ~= nil then
        SPSBuyStationEvent.sendState(placeable, fillTypeIndex, systemId)
    end
end

function SlurryPipeManager:getPlaceableEntry(placeable)
    for _, entry in ipairs(self.registeredPlaceables) do
        if entry.placeable == placeable then return entry end
    end
    return nil
end

function SlurryPipeManager:isVehicleSelfPowered(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then
            return entry.selfPowered == true
        end
    end
    return false
end

function SlurryPipeManager:isVehicleAgitatorOnly(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then return entry.agitatorOnly == true end
    end
    return false
end

function SlurryPipeManager:isVehiclePumpMixer(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then return entry.pumpMixer == true end
    end
    return false
end

-- [SPS 1.0.1.8] Pump mixer valve = its lever. The lever is a Cylindered movingTool (position synced by Cylindered), so
-- every peer derives the same state.valveOpen from it each frame: open while the lever is past half its open angle.
function SlurryPipeManager:tickPumpMixerValves()
    for _, vEntry in ipairs(self.registeredVehicles) do
        local lever = vEntry.pumpMixerValveLever
        if vEntry.pumpMixer and lever ~= nil and vEntry.state ~= nil and entityExists(lever) then
            local rx = getRotation(lever)
            local openRot = vEntry.pumpMixerValveOpenRot or math.rad(15)
            local open = openRot ~= 0 and (rx / openRot) >= 0.5
            if vEntry.state.valveOpen ~= open then
                vEntry.state.valveOpen = open
                if SPSDebugConfig ~= nil and SPSDebugConfig.isOn("SPSM_Flow") then
                    print(string.format("[SPS PUMPMIX] valve %s (lever %.1f deg) on %s", open and "OPEN" or "closed",
                        math.deg(rx), tostring(vEntry.vehicle.configFileName)))
                end
            end
        end
    end
end

function SlurryPipeManager:isVehicleConduit(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then return entry.conduit == true end
    end
    return false
end

-- [SPS 1.0.2.3] 2026-12-26 <hideNodes><node animated="true"/>: the SPS nodes beside a held-hidden node take that
-- node's own visibility flag (the building's animation still writes it). Change-gated, runs on every peer.
function SlurryPipeManager:tickLidHoseMirrors()
    local list = self._lidHoseMirrors
    for i = #list, 1, -1 do
        local m = list[i]
        if not entityExists(m.source) then
            table.remove(list, i)
        else
            local v = getVisibility(m.source)
            if m.last ~= v then
                m.last = v
                for _, t in ipairs(m.targets) do
                    if entityExists(t) then setVisibility(t, v) end
                end
            end
        end
    end
end

function SlurryPipeManager:update(dt)
	self._updateCount = (self._updateCount or 0) + 1
	-- [SPS 1.0.2.0] leak puddles: server-side drying / cap, client-side async visual creation
	if SPSSpill ~= nil and SPSSpill.update ~= nil then SPSSpill.update(dt) end
	-- [SPS 1.0.2.0] leaks from stores / 80 mm fittings with the valve left open (server) + the leak streams (client)
	if self.tickLeaks ~= nil then self:tickLeaks(dt) end
	if self.updateLeakStreams ~= nil then self:updateLeakStreams(dt) end
	if self._doorRulePending ~= nil and self.tickDoorPipeRules ~= nil then self:tickDoorPipeRules(dt) end   -- [SPS 1.0.2.3] door rule
	if g_client ~= nil and self.scanDoorPipeRules ~= nil then self:scanDoorPipeRules(dt) end   -- [SPS 1.0.2.3] ...on every door
	if self._lidHoseMirrors ~= nil then self:tickLidHoseMirrors() end   -- [SPS 1.0.2.3] SPS connector follows the building's lid animation

	-- [SPS MP] Send the initial state dump to any client whose connection has
	-- become ready for events (Connection:sendEvent drops events before then).
	self:_processJoinDumps(dt)
	-- [SPS MP] Create any bez visuals that were queued while the pipe visual was
	-- still async-loading (join-dump bonds applied mid map-load).
	self:_drainPendingPipeVisuals()
	-- [SPS 1.0.2.0 MP] client-side retries of join-dump plugs / joins / stows that arrived before their objects registered
	if self._physTryResolveDeferred ~= nil then self:_physTryResolveDeferred() end
	-- [SPS MP] Re-send IBC-spawn connects after the vehicle has network-synced
	-- (see the queue site in the IBC-loaded callback). Server only, 2 attempts.
	if g_server ~= nil and self._pendingIbcConnectResends ~= nil and #self._pendingIbcConnectResends > 0 then
		local now = g_time or 0
		for i = #self._pendingIbcConnectResends, 1, -1 do
			local e = self._pendingIbcConnectResends[i]
			if now >= e.nextAt then
				-- [SPS MP] Only re-send while the bond STILL EXISTS server-side.
				-- Without this check the re-send resurrected hoses the player had
				-- just removed (guest removes -> re-send re-connects it on clients;
				-- host stayed removed because the broadcast only reaches clients).
				local cA = nil
				if self._findSprayerCouplingById ~= nil then
					-- IBC source vehicles register into registeredSprayerPlaceables,
					-- so try both lists (mirrors the existing lookup pattern).
					cA = self:_findSprayerCouplingById(e.ownerA, e.idA, false)
					  or self:_findSprayerCouplingById(e.ownerA, e.idA, true)
				end
				if cA == nil or not cA.isConnected then
					SlurryPipeManager.logMP(string.format(
						"[SPS MP] IBC connect re-send CANCELLED idA=%s idB=%s (bond no longer live)",
						tostring(e.idA), tostring(e.idB)))
					table.remove(self._pendingIbcConnectResends, i)
				else
					if e.ownerA ~= nil and e.ownerB ~= nil and SPSSprayerConnectEvent ~= nil then
						SPSSprayerConnectEvent.sendEvent(e.ownerA, e.idA, e.ownerB, e.idB)
						SlurryPipeManager.logMP(string.format(
							"[SPS MP] IBC connect RE-SENT idA=%s idB=%s attempt=%d",
							tostring(e.idA), tostring(e.idB), e.attempts + 1))
					end
					e.attempts = e.attempts + 1
					e.nextAt   = now + 1000
					if e.attempts >= 8 or e.ownerA == nil or e.ownerB == nil then
						table.remove(self._pendingIbcConnectResends, i)
					end
				end
			end
		end
	end
	-- [SPS AI GATE] player<->AI transition detection must run before anything
	-- else this tick so suspend/resume happens ahead of pressure/flow/blockage.
	self:updateAIGate(dt)
	if SPSChemMix ~= nil then SPSChemMix.update(dt) end   -- [SPS CHEM 2026-11-05] books -> clients (throttled)
	if SPSChemStation ~= nil and SPSChemStation.update ~= nil then SPSChemStation.update(dt) end   -- [SPS CHEM 2026-11-09] bowl handle follows the pour
	if SPSFillSound ~= nil then SPSFillSound.update(dt) end   -- [SPS 2026-11-06] fill / pipe sounds on / off -> clients
	self:updateActivatableGate(dt)   -- [SPS GATE 2026-10-28] proximity-gated activatable registration
	self:updateSpreaderAnimations(dt)
	self:updatePumpSounds(dt)

	-- Fixed placeable PTO agitator: validate held connections, drive running
	-- state + agitation (server), spin blades (all peers).
	if SPSFixedAgitator ~= nil then
		SPSFixedAgitator.updateAll(self, dt)
	end
	
    -- Tick coupler animations (connector + valve, vehicles + placeables).
    -- Each instance is a no-op when not playing.
    if SPSCouplerAnimator ~= nil then
        for _, vEntry in ipairs(self.registeredVehicles) do
            if vEntry.couplingEntries ~= nil then
                for _, c in ipairs(vEntry.couplingEntries) do
                    if c.connectorAnim ~= nil then SPSCouplerAnimator.update(c.connectorAnim, dt) end
                    if c.valveAnim     ~= nil then SPSCouplerAnimator.update(c.valveAnim,     dt) end
                end
            end
        end
        for _, pEntry in ipairs(self.registeredPlaceables) do
            if pEntry.storeCouplings ~= nil then
                for _, c in ipairs(pEntry.storeCouplings) do
                    if c.connectorAnim ~= nil then SPSCouplerAnimator.update(c.connectorAnim, dt) end
                    if c.valveAnim     ~= nil then SPSCouplerAnimator.update(c.valveAnim,     dt) end
                end
            end
        end
        if SPSBottleLabel ~= nil then SPSBottleLabel.update(dt) end   -- [SPS 2026-12-12] chem bottle labels follow the product
        -- Sprayer coupler animations (connector + valve)
        for _, sEntry in ipairs(self.registeredSprayerVehicles) do
            if sEntry.couplings ~= nil then
                for _, c in ipairs(sEntry.couplings) do
                    if c.connectorAnim ~= nil then SPSCouplerAnimator.update(c.connectorAnim, dt) end
                    if c.valveAnim     ~= nil then SPSCouplerAnimator.update(c.valveAnim,     dt) end
                end
            end
            -- [SPS 1.0.2.0] auto-close: door waiting for the chem bowl to fold in (SPSM_Sprayers)
            if sEntry._pendingDoorClose ~= nil then self:tickSprayerPendingDoorClose(sEntry) end
            -- [SPS 2026-12-12] <valvePanel>: valve levers follow the sprayer's state (SPSValvePanel)
            if sEntry.valvePanel ~= nil and SPSValvePanel ~= nil then SPSValvePanel.update(self, sEntry) end
            if sEntry.handLance ~= nil and SPSValvePanel ~= nil then SPSValvePanel.updateLance(self, sEntry, dt) end
            -- [SPS 1.0.2.0] <pump directionAnimation="...">: three-position lever (UX5201 chem station).
            -- 0.5 = no pipe on any coupling (rest pose), 1 = pipe on + FILL, 0 = pipe on + EMPTY. Every peer
            -- derives it from the synced connect / direction state, so the moves are local (noEventSend).
            -- Same stop-time technique as SPSM_Flow updateDirectionAnimation (TSA changeover lever).
            local dAnim = sEntry.directionAnimName
            local v = sEntry.object
            if dAnim ~= nil and v ~= nil and v.getAnimationExists ~= nil and v:getAnimationExists(dAnim) then
                local connected = false
                for _, c in ipairs(sEntry.couplings or {}) do
                    if c.isConnected then connected = true break end
                end
                local target = 0.5
                if connected then
                    target = (sEntry.state ~= nil and sEntry.state.direction == SPS_SPRAYER_DIRECTION_FILL) and 1 or 0
                end
                if sEntry._dirAnimTarget == nil then
                    v:setAnimationTime(dAnim, target, true)
                    sEntry._dirAnimTarget = target
                elseif sEntry._dirAnimTarget ~= target then
                    sEntry._dirAnimTarget = target
                    local cur = v:getAnimationTime(dAnim) or 0
                    v:setAnimationStopTime(dAnim, target)
                    v:playAnimation(dAnim, target > cur and 1 or -1, cur, true)
                end
            end
        end
        for _, sEntry in ipairs(self.registeredSprayerPlaceables) do
            if sEntry.couplings ~= nil then
                for _, c in ipairs(sEntry.couplings) do
                    if c.connectorAnim ~= nil then SPSCouplerAnimator.update(c.connectorAnim, dt) end
                    if c.valveAnim     ~= nil then SPSCouplerAnimator.update(c.valveAnim,     dt) end
                end
            end
        end
    end
    
    -- Conduit HUD: addInfoExtension must be called every frame.
    -- g_currentMission.controlledVehicle is always nil in FS25 — use
    -- getIsActiveForInput to detect when the player is in the pump's cab.
    if g_currentMission ~= nil then
        for _, entry in ipairs(self.registeredVehicles) do
            if (entry.conduit or entry.pumpMixer) and entry.hudExtension ~= nil and entry.vehicle.isClient then
                -- [SPS 1.0.1.8] the flow meter samples every frame (rate / pumped total keep counting while not viewed)
                entry.hudExtension:sample()
                if entry.vehicle:getIsActiveForInput(false) then
                    g_currentMission.hud:addInfoExtension(entry.hudExtension)
                end
            end
        end
    end
 
    -- Pressure engine: stored-pressure build/drain/purge per registered pump vehicle.
    -- Server-authoritative. Stored-pressure model — flow scaling, spreader
    -- gates and HUD consume state.pressure from Phase 3 onward.
    if g_server ~= nil then
        self:updatePressure(dt)
    end
    self:updateBlockages(dt)

    -- [SPS 1.0.1.5] Front-mount receiver refresh: derived from Giants connection
    -- hose state on ALL peers (deterministic from synced attach state), so this
    -- deliberately runs client-side too — no server gate, no sync events.
    if self.updateFrontMounts ~= nil then
        self:updateFrontMounts(dt)
    end

    -- [SPS 1.0.1.8 PERF] The store passes below (pool reconcile, crust growth, crust sync, agitator scan) walk
    -- every placeable/store; they are driven by fill deltas and the monotonic game clock, so running them on a
    -- 200 ms tick instead of every frame gives the same result at a fraction of the cost.
    self._storeTickAcc = (self._storeTickAcc or 0) + dt
    local storeTick = self._storeTickAcc >= SlurryPipeManager.STORE_TICK_MS
    if storeTick then self._storeTickAcc = 0 end

    -- Reconcile each store's dry-matter pool against its actual total every tick. Slurry
    -- added or removed outside the SPS pipe system (vanilla loading station, AI, map
    -- presets, console) carries no dry matter on its own, so a rise is treated as fresh
    -- slurry (DM_FRESH) and a fall as a proportional draw. SPS transfers keep _lastTotal
    -- in step themselves, so they are never double-counted here.
    if storeTick and g_server ~= nil and self:isFeatureEnabled() then
        -- [SPS 1.0.0.9.31] Iterate every store on the placeable, not just the primary.
        -- The gate moved from pEntry.agitatorEnabled to the per-store thickeningEnabled
        -- flag, which registerPlaceable sets from pEntry.agitatorEnabled for every
        -- legacy placeable — so single-store behaviour is unchanged.
        for _, pEntry in ipairs(self.registeredPlaceables) do
            for _, se in ipairs(self:getStoreSources(pEntry)) do
                if se.thickeningEnabled and se.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
                    self:_reconcileStorePools(se)
                end
            end
        end
    end

    -- [SPS Crust] Drive each crust plane's local Y = settle * maxRise every tick. The
    -- crust mesh is a child of the engine-driven fill plane (re-parented at registration),
    -- so it already tracks the slurry surface; this only adds the rise as the crust forms.
    -- Server-authoritative, since settle is server state. Flush at settle 0, full at 1.0.
    if g_server ~= nil and self:isFeatureEnabled() then
        for _, pEntry in ipairs(self.registeredPlaceables) do
            for _, se in ipairs(self:getStoreSources(pEntry)) do
                if se.crustPlaneNode ~= nil and se.crustPlaneNode ~= 0 then
                    local y = (se.settle or 0) * (se.crustMaxRise or 0)
                    if se._crustPlaneY ~= y then   -- [SPS 1.0.1.8 PERF] only when the crust moved
                        se._crustPlaneY = y
                        setTranslation(se.crustPlaneNode, 0, y, 0)
                    end
                end
            end
        end
    end

    -- [SPS 1.0.0.9.31] Drive SPS-owned fill planes from their store level. A silo's
    -- plane is moved by the engine and is never touched here; a production point has
    -- no such driver, so its plane is ours to move. Runs on server AND client and
    -- outside the realism gate — this is the visual for a vanilla storage level, and
    -- vanilla syncs those levels itself, so both sides derive the same height.
    if SlurryPipeManager.updateStorePlanes ~= nil then
        self:updateStorePlanes()
    end

    -- [SPS CRUST v1.0.0.10.2] Crust growth: an unmixed store crusts continuously.
    -- Driven per tick off the shared monotonic game clock rather than the old
    -- whole-day step, so the crust plane rises smoothly instead of jumping once per
    -- in-game day, and the rate is now ABSOLUTE (CRUST_GROW_HOURS) instead of being
    -- scaled by daysPerPeriod. Mixing (applyAgitation) drives it back down; the moment
    -- mixing stops it starts climbing again. Only while the store holds slurry.
    --
    -- The clock is consumed ONCE per tick into a local, then applied to every store,
    -- so all stores advance in lockstep and no store can be charged twice. The
    -- previous _lastMonotonicDay catch-up is no longer needed: a time jump (sleep,
    -- fast-forward, load) simply arrives as a larger hour delta.
    if storeTick and g_server ~= nil and self:isFeatureEnabled() then
        local growHours = self:consumeGameHours(self, "_crustGrowHourStamp")
        if growHours > 0 and SlurryPipeManager.CRUST_GROW_HOURS > 0 then
            local basePerHour = 1.0 / SlurryPipeManager.CRUST_GROW_HOURS
            for _, pEntry in ipairs(self.registeredPlaceables) do
                -- Per-store XML multiplier: covered tanks crust slower, open lagoons faster.
                local growMult = SlurryPipeManager.clampCrustMult(pEntry.crustGrowMult)
                local gain     = basePerHour * growHours * growMult
                if gain > 0 then
                    for _, se in ipairs(self:getStoreSources(pEntry)) do
                        if se.thickeningEnabled and se.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
                            self:_ensureStorePools(se)
                            if self:_getStoreTotalFill(se) > 0 then
                                local before = se.settle or 0
                                se.settle = math.min(1.0, before + gain)
                                -- [SPS PERF] settle moves a hair EVERY tick for the whole
                                -- 720-hour grow window, and updateVisibility walks every
                                -- scattered plant. Refresh the foliage only when settle has
                                -- moved >= 0.002 since the last refresh — the same quantum
                                -- SPSStoreCrustEvent uses, so visuals and MP state step
                                -- together (max visual error: 0.002 * crustMaxRise).
                                if se.settle ~= before and SPSCrustVegetation ~= nil
                                and math.abs(se.settle - (se._foliageSettle or -1)) >= 0.002 then
                                    se._foliageSettle = se.settle
                                    SPSCrustVegetation.updateVisibility(pEntry, se)
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- [SPS MP] Replicate store crust/thickness to clients. All store aging, mixing
    -- and fill are server-authoritative and the driving loops above are server-gated,
    -- so the guest's solids/settle never move on their own — its crust plane stays
    -- flat and its foliage/HUD read thickness 0. Broadcast the two pool values, gated
    -- on a material change in settle or dry-matter fraction so it only sends when the
    -- crust visibly moves (grows per in-game day; DM changes on fill/deposit/mix).
    if storeTick and g_server ~= nil and self:isFeatureEnabled() then
        -- [SPS 1.0.0.9.31] One send per store, carrying the 1-based store index so a
        -- multi-lagoon placeable's crusts stay independent across the wire. Index 1 is
        -- the primary sourceEntry, which is what every single-store placeable sends.
        for _, pEntry in ipairs(self.registeredPlaceables) do
            local sources = self:getStoreSources(pEntry)
            for i, se in ipairs(sources) do
                if se.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
                    local solids = se.solids or 0
                    local settle = se.settle or 0
                    local total  = self:_getStoreTotalFill(se)
                    local dm     = (total > 0) and (solids / total) or 0
                    if se._syncedSettle == nil
                    or math.abs(settle - se._syncedSettle) > 0.002
                    or math.abs(dm - (se._syncedDM or -1)) > 0.002 then
                        se._syncedSettle = settle
                        se._syncedDM     = dm
                        SPSStoreCrustEvent.sendEvent(pEntry.placeable, solids, settle, i)
                    end
                end
            end
        end
    end

    -- Manager-driven agitator: runs for any registered vehicle with an agitatorTipNode.
    -- No specialization required — works for any vehicle type including ModHub mods.
    -- [SPS CRUST v1.0.0.10.2] Each agitator now consumes the shared monotonic game
    -- clock through its OWN per-entry stamp rather than a single dt-derived scalar.
    -- The stamp is released the moment the agitator goes inactive, so a mixer that is
    -- lifted out, has its PTO pulled, or whose tractor is switched off cannot bank
    -- idle time and dump it as one huge mixing step when it restarts.
    if storeTick and g_server ~= nil and self:isFeatureEnabled() then
        for _, vEntry in ipairs(self.registeredVehicles) do
            if vEntry.agitatorTipNode ~= nil and entityExists(vEntry.agitatorTipNode) then
                local tipNode = vEntry.agitatorTipNode
                local ptoOk   = SlurryPipeSystemOverride.isPTOConnected(vEntry.vehicle)
                local motorOk = false
                local root    = vEntry.vehicle:getRootVehicle()
                if root ~= nil and root.getIsMotorStarted ~= nil then
                    motorOk = root:getIsMotorStarted()
                end
                local wasActive = vEntry.agitatorIsActive
                if vEntry.agitatorRequiresTurnedOn and vEntry.vehicle.getIsTurnedOn ~= nil
                   and not vEntry.vehicle:getIsTurnedOn() then
                    ptoOk = false
                end
                if ptoOk and motorOk then
                    -- Find matching sourceEntry by bounds and surface Y
                    local tx, ty, tz   = getWorldTranslation(tipNode)
                    local foundEntry   = nil
                    for _, pEntry in ipairs(self.registeredPlaceables) do
                        for _, se in ipairs(self:getStoreSources(pEntry)) do
                            if se.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE
                            and se.planeBounds ~= nil then
                                if SlurryNodeUtil.isNodeInPlaneBounds(tipNode, se.planeBounds) then
                                    local surfY = SlurryNodeUtil.getSurfaceWorldY(se, tx, tz)
                                    if surfY ~= -math.huge and ty <= surfY then
                                        foundEntry = se
                                        break
                                    end
                                end
                            end
                        end
                        if foundEntry ~= nil then break end
                    end
                    vEntry.agitatorIsActive = foundEntry ~= nil
                    if foundEntry ~= nil then
                        local hours = self:consumeGameHours(vEntry, "_agitatorHourStamp")
                        if hours > 0 then
                            self:applyAgitation(foundEntry, hours, vEntry.agitatorCrustMix)
                        end
                    else
                        -- Submerged check failed this tick: stop the clock so the time
                        -- spent out of the slurry is never charged as mixing.
                        self:releaseGameHours(vEntry, "_agitatorHourStamp")
                    end
                else
                    vEntry.agitatorIsActive = false
                    self:releaseGameHours(vEntry, "_agitatorHourStamp")
                end
                -- Sync state change to clients
                if vEntry.agitatorIsActive ~= wasActive then
                    SlurryAgitatorEvent.sendEvent(vEntry.vehicle, vEntry.agitatorIsActive)
                end
            end
        end
    end

    -- Vehicle positions are not finalised at onFinishedLoading time so the coupling
    -- position check in tryResolvePendingConnections can fail at registration. By
    -- retrying each tick until vehicles have settled, we catch late-registering vehicles.
    -- [SPS 1.0.1.8] physical pipes: re-plug / re-join saved ends once their owners have registered (no tick cap:
    -- a partner vehicle may stream in late; each entry gives up on its own after SPS_PHYS_RESTORE_TICKS).
    if self._physRestores ~= nil and #self._physRestores > 0 and self._physTryResolveRestores ~= nil then
        self:_physTryResolveRestores()
    end
    -- [SPS 1.0.1.8] re-open saved valves on restored physical pipe ends (waits for each coupling to connect)
    if self._physValveRestores ~= nil and #self._physValveRestores > 0 and self._physTryRestoreValves ~= nil then
        self:_physTryRestoreValves()
    end
    if self._physHangerRestores ~= nil and #self._physHangerRestores > 0 and self._physTryRestoreHangers ~= nil then
        self:_physTryRestoreHangers()
    end
    if self._dsRestores ~= nil and #self._dsRestores > 0 and self._dsTryResolveRestores ~= nil then
        self:_dsTryResolveRestores()
    end
    if self._updateCount <= 300 then
        if #self.pendingConnections > 0 or #self.pendingChains > 0 or #self.pendingDeployedCouplings > 0
        or (self._pendingSavedSprayerConnects ~= nil and #self._pendingSavedSprayerConnects > 0)
        or (self._pendingSavedLiquidLaneConnects ~= nil and #self._pendingSavedLiquidLaneConnects > 0) then
            self:tryResolvePendingConnections()
        end
    end
 
    -- Motor/PTO guard: stop pump if tractor engine off or PTO disconnected.
    -- Runs server-side only. Only checks PTO-driven spreader vehicles because:
    --   - selfPowered vehicles have their own power source (no tractor needed)
    --   - non-spreader vehicles are already gated by setIsTurnedOn/getCanBeTurnedOn
    --   - spreader vehicles use state.pumpRunning directly and need explicit cleanup
    if g_server ~= nil then
        for _, entry in ipairs(self.registeredVehicles) do
            local vehicle = entry.vehicle
            local state   = entry.state
            if state.pumpRunning and not self:isVehicleSelfPowered(vehicle) and self:vehicleHasSpreader(vehicle) then
                local root    = vehicle:getRootVehicle()
                local motorOk = root ~= nil and root.getIsMotorStarted ~= nil and root:getIsMotorStarted()
                local ptoOk   = SlurryPipeSystemOverride.isPTOConnected(vehicle)
                if not motorOk or not ptoOk then
                    state.pumpRunning = false
                    -- Spreader valve intentionally left OPEN. Stored pressure must
                    -- keep pushing slurry out (tapering) until it drains below
                    -- minThreshold. updatePressure priority 3 (valve open + PTO off)
                    -- handles the drain; force-closing here would freeze pressure
                    -- (priority 4 HOLD) and stop discharge instantly.
                    if state.valveOpen then
                        state.valveOpen = false
                    end
                    vehicle:setIsTurnedOn(false)
                    SPSSelfPumpStateEvent.sendEvent(vehicle, false)
                    self:updateActionEventTexts(vehicle)
                end
            end
        end
    end

    -- Spreader turn-state driver (server-authoritative).
    -- The spraying component must be turned on whenever discharge SHOULD be flowing,
    -- which is decided purely by SPS state (shouldSpreaderBeOn): pump running, OR a
    -- spreader valve open with stored pressure at/above minThreshold. This is what
    -- makes the "build pressure -> pump off -> open valve" sequence start spreading,
    -- and what tapers/stops it cleanly when pressure drains or the valve closes.
    -- It replaces the old fold-based bar sync (getIsLowered was unreliable on some
    -- bars, so a bar only ever came on via a pump press) and the separate taper-off.
    --   - Built-in self-spreaders (RossMore, Joskin): the tanker's OWN sprayer work
    --     area is gated by TurnOnVehicle on getIsTurnedOn(), so drive the tanker.
    --   - Attached-implement spreaders (Samson, Oxbo): drive each attached bar (its
    --     work area needs the bar turned on); the tanker fill unit is kept live via
    --     getIsFillUnitActive. The tanker is also driven for PTO sounds/animations.
    -- setIsTurnedOn is a no-op when already in the requested state, so SetTurnedOnEvent
    -- only fires on a real change.
    if g_server ~= nil then
        for _, entry in ipairs(self.registeredVehicles) do
            local vehicle = entry.vehicle
            -- Skip spreader implements (dribble bars registered for blockage nodes):
            -- they have spec_dischargeable so vehicleHasSpreader is true, but they are
            -- NOT their own controller. Driving them here would compute wantOn from their
            -- empty self-state (false) and fight the real tanker's pass that wants them on
            -- (the cause of the DB icon never going green). The tanker's pass below drives
            -- them via findAttachedDribbleBars.
            if not self:isSpreaderImplement(vehicle) and self:vehicleHasSpreader(vehicle)
               and not self:isAIControlled(vehicle) then
                local wantOn = self:shouldSpreaderBeOn(vehicle)
                if vehicle.getIsTurnedOn ~= nil and vehicle.setIsTurnedOn ~= nil
                   and wantOn ~= vehicle:getIsTurnedOn() then
                    vehicle:setIsTurnedOn(wantOn)
                end
                for _, bar in ipairs(self:findAttachedDribbleBars(vehicle)) do
                    if bar.getIsTurnedOn ~= nil and bar.setIsTurnedOn ~= nil
                       and wantOn ~= bar:getIsTurnedOn() then
                        bar:setIsTurnedOn(wantOn)
                    end
                end
            end
        end
    end

    -- [SPS AI GATE] Deterministic AI spreader turn-on (vanilla / Courseplay).
    -- Some vehicle configs never turn their spreader on through vanilla's AI
    -- controlledAction path (no activateOnLowering, folded at start, action
    -- registered late) — the Joskin Cobra is one: every gate reads "allowed" yet
    -- isTurnedOn stays false. So under AI we drive the turn state directly from
    -- the canonical line signal: getIsAIImplementInLine() (spec_aiImplement.
    -- isLineStarted, set by AIImplement.aiImplementStartLine/EndLine) is true ONLY
    -- while the worker is actually working a field line and false on headland
    -- turns and transport. Matching the turn state to it is exactly what vanilla
    -- intends — and because the vehicles vanilla already turns on correctly derive
    -- from the same isLineStarted, this agrees with them and is a no-op there
    -- (setIsTurnedOn fires no SetTurnedOnEvent when the state is unchanged), so it
    -- never fights the already-working Farmtech/Kaweco. It simply fills the gap for
    -- the configs vanilla leaves off. AutoDrive (pure route driving, never starts a
    -- field line) keeps isLineStarted false, so the spreader stays off under AD —
    -- correct, since AD is transport, not field spreading.
    if g_server ~= nil then
        for _, entry in ipairs(self.registeredVehicles) do
            local vehicle = entry.vehicle
            if vehicle ~= nil
               and not self:isSpreaderImplement(vehicle)
               and self:vehicleHasSpreader(vehicle)
               and self:isAIControlled(vehicle)
               and not self:isShearBoltSnapped(vehicle) then
                local bars = self:findAttachedDribbleBars(vehicle)
                -- On line if the tanker itself OR any attached dribble bar (the
                -- actual AI implement on a Kaweco/Bomech-style rig) is in line.
                local inLine = false
                if vehicle.getIsAIImplementInLine ~= nil and vehicle:getIsAIImplementInLine() then
                    inLine = true
                end
                if not inLine then
                    for _, bar in ipairs(bars) do
                        if bar.getIsAIImplementInLine ~= nil and bar:getIsAIImplementInLine() then
                            inLine = true
                            break
                        end
                    end
                end
                if vehicle.getIsTurnedOn ~= nil and vehicle.setIsTurnedOn ~= nil
                   and inLine ~= vehicle:getIsTurnedOn() then
                    vehicle:setIsTurnedOn(inLine)
                end
                for _, bar in ipairs(bars) do
                    if bar.getIsTurnedOn ~= nil and bar.setIsTurnedOn ~= nil
                       and inLine ~= bar:getIsTurnedOn() then
                        bar:setIsTurnedOn(inLine)
                    end
                end
            end
        end
    end
 
    -- Update all pipe chains (live segment tracking + docking station bezier)
    for _, chain in ipairs(self.pipeChains) do
        chain:update(dt)
    end
 
    -- Pipe anim node: driven by isDeployed state on deployable couplings.
    -- Only override when deployed — when not deployed let Giants animation control the node.
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.pipeAnimNode ~= nil and pEntry.pipeAnimNode ~= 0 then
            local deployed = false
            for _, sc in ipairs(pEntry.storeCouplings) do
                if sc.deployable and sc.isDeployed then
                    deployed = true
                    break
                end
            end
            if deployed then
                setRotation(pEntry.pipeAnimNode, pEntry.pipeAnimRX, pEntry.pipeAnimRY, pEntry.pipeAnimRZ)
            end
        end
    end
 
    -- ----------------------------------------------------------------------
    -- [SPS #2] Precision Farming spray-effect continuity during the taper.
    -- Runs on ALL peers (spray effects are client-side), so it sits BEFORE the
    -- server-only gate below. PF only drives its spray effect while
    -- getIsTurnedOn() is true (its onUpdateTick gate + internal re-check in
    -- ExtendedSprayer:updateSprayerEffectState), so during the stored-pressure
    -- taper (PTO off, turnOn off) PF drops the visuals even though slurry is
    -- still being applied. We drive that rear discharge effect ourselves via
    -- _driveSprayerEffect (the same g_effectManager/g_soundManager/g_animationManager
    -- operations PF uses, taken off self.spec_sprayer) while the taper is active, and
    -- stop it when the valve closes or pressure falls below min. The real turnOn (green
    -- icon / PTO / sound) is left untouched. Guarded per-implement on PF being present
    -- (getIsPrecisionSprayingRequired registered) and on having a sprayer; a pure no-op
    -- without Precision Farming.
    -- ----------------------------------------------------------------------
    do
        for _, vEntry in ipairs(self.registeredVehicles) do
            local vehicle = vEntry.vehicle
            local state   = vEntry.state
            if vehicle ~= nil and state ~= nil
               and not self:isSpreaderImplement(vehicle)
               and self:vehicleHasSpreader(vehicle)
               and not self:isShearBoltSnapped(vehicle)   -- leave snap/repair scenario untouched
               and not self:isAIControlled(vehicle) then  -- [SPS AI GATE] AI owns the effect (vanilla)

                local discharging = self:isSpreaderDischargeActive(vehicle)

                -- Spreader implement(s): the tanker itself (built-in plate) plus any
                -- attached dribble bars.
                local candidates = { vehicle }
                for _, bar in ipairs(self:findAttachedDribbleBars(vehicle)) do
                    candidates[#candidates + 1] = bar
                end

                -- [SPS 1.0.1.6] Gravity dribble visual: while discharging with no
                -- charge built the spread effect runs SMALL -- density follows the
                -- same scalar as the rate (gravityFlowScalar -> 1.0 as pressure
                -- builds). g_effectManager:setDensity skips effects without the
                -- API, so this is safe on any effect set. Cached per implement so
                -- healthy frames cost one compare.
                do
                    local dens = 1.0
                    if discharging and self.getSpreaderPressureScalar ~= nil then
                        dens = self:getSpreaderPressureScalar(vehicle) or 1.0
                    end
                    -- Scalar is continuous with pressure now: quantise to 0.05
                    -- steps so the cached compare stops per-frame micro-updates.
                    dens = math.floor(dens * 20 + 0.5) / 20
                    for _, sv in ipairs(candidates) do
                        local specS = sv ~= nil and sv.spec_sprayer or nil
                        if specS ~= nil and sv._spsEffectDensity ~= dens then
                            sv._spsEffectDensity = dens
                            if specS.effects ~= nil then
                                g_effectManager:setDensity(specS.effects, dens)
                            end
                            if specS.sprayTypes ~= nil then
                                for _, st in ipairs(specS.sprayTypes) do
                                    if st.effects ~= nil then
                                        g_effectManager:setDensity(st.effects, dens)
                                    end
                                end
                            end
                        end
                    end
                end

                for _, sv in ipairs(candidates) do
                    if sv ~= nil and sv.getIsPrecisionSprayingRequired ~= nil then  -- PF present on this implement
                        local realOn = (sv.getIsTurnedOn ~= nil) and sv:getIsTurnedOn()
                        if not realOn then
                            -- Desired effect state during the taper: on while discharging AND
                            -- PF itself would show it (precision required + effects visible).
                            -- We evaluate PF's non-turnOn gates directly; turnOn is the only
                            -- thing we override.
                            local wantOn = (state.spreaderValveOpen == true) and discharging
                            if wantOn and sv.getIsPrecisionSprayingRequired ~= nil then
                                wantOn = sv:getIsPrecisionSprayingRequired()
                            end
                            if wantOn and sv.getAreEffectsVisible ~= nil then
                                wantOn = sv:getAreEffectsVisible()
                            end

                            if wantOn and sv._spsPfEffectOn ~= true then
                                -- START the rear discharge effect directly (PF's latch would
                                -- otherwise block a re-assert through PF's own function).
                                self:_driveSprayerEffect(sv, true)
                                sv._spsPfEffectOn = true
                            elseif (not wantOn) and sv._spsPfEffectOn == true then
                                -- STOP cleanly when discharging ends or the valve closes.
                                self:_driveSprayerEffect(sv, false)
                                sv._spsPfEffectOn = false
                            end
                        elseif sv._spsPfEffectOn == true then
                            -- Real turnOn returned (pump re-engaged): PF owns the effect again
                            -- (its onTurnedOn already forced an update). Just clear our flag.
                            sv._spsPfEffectOn = false
                        end
                    end
                end
            end
        end
    end

    -- [SPS MP] Client-side bezier reshape. The per-tick pipe-update loop below
    -- runs only after the following server-only early-return, so on a client the
    -- bez pipe is shaped once at createPipe (often while the vehicle is still at a
    -- transient load pose) and never corrected — leaving it malformed. Run the same
    -- reshape here for clients so the hose follows its couplers every tick.
    if g_server == nil and g_spsPipeVisual ~= nil then
        for _, pipeData in pairs(self.activePipes) do
            if pipeData.couplingA.mountNode ~= nil and pipeData.couplingB.mountNode ~= nil then
                g_spsPipeVisual:updatePipe(pipeData.inst)
            end
        end
    end

    -- [SPS 1.0.1.4] Arm detection + stream effects on CLIENTS.
    --
    -- detectArmConnection does two jobs: it resolves arm.isConnected/foundSource
    -- from node geometry, AND it starts/stops the suction & discharge effects.
    -- Its only call site used to sit below the server gate, so on a dedicated
    -- server NOBODY ran it where a player could see: the headless server
    -- computed it, and connected clients never did. A filling tanker therefore
    -- looked completely inert to every player — no suction stream, no smoke —
    -- while litres moved silently. A listen server hid the bug because the host
    -- is also the server, which is why it "works in single-player".
    --
    -- Safe to run client-side: it is read-only geometry over vanilla-synced
    -- transforms, and every other input is already synced — valveOpen via
    -- SlurryFlowStateEvent, pressure via SPSPressureStateEvent, fill levels by
    -- vanilla. Its two callbacks are inert on a client: onArmConnected is an
    -- empty function and onArmDisconnected only clears self.activeFlows, which
    -- clients never populate. resolveVehicleSource is likewise pure bookkeeping
    -- over SPS-local tables (it builds a descriptor from spec_fillVolume /
    -- spec_fillUnit) and is needed here so an arm drawing from another VEHICLE
    -- finds its source — placeable sources are already registered on all peers
    -- via Placeable.finalizePlacement.
    --
    -- Server ordering is deliberately untouched: the server still runs its own
    -- identical pass further down. This branch is client-only.
    if g_server == nil then
        for _, vEntry in ipairs(self.registeredVehicles) do
            if vEntry.sourceEntry == nil and vEntry.vehicle.spec_fillUnit ~= nil then
                self:resolveVehicleSource(vEntry.vehicle)
            end
        end

        self:tickBootDeform(dt)

        if self.tickDrawbarSuspension ~= nil then self:tickDrawbarSuspension(dt) end   -- [SPS 1.0.2.0]
        if self.tickSpreadPressure ~= nil then self:tickSpreadPressure(dt) end   -- [SPS 1.0.2.0] HVP spreading back pressure (every machine)
        if self.tickGauges ~= nil then self:tickGauges(dt) end   -- [SPS 1.0.2.0] pressure gauge needles (visual)
        self:tickPumpMixerValves()
        self:tickValveAnimations()
        self:tickBootPortAnimations()
        self.armDetectTick = (self.armDetectTick or 0) + 1
        if self.armDetectTick >= 3 then
            self.armDetectTick = 0
            for _, entry in ipairs(self.registeredVehicles) do
                for _, arm in ipairs(entry.armEntries) do
                    self:detectArmConnection(entry.vehicle, entry, arm)
                end
            end
        end
        return
    end

    -- Drive placeable inlet effects per-coupling — only fires for couplings that have effects declared
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.storeCouplings ~= nil then
            for _, sc in ipairs(pEntry.storeCouplings) do
            if sc.pipeEffects ~= nil then
                local shouldPlay = false
                if sc.isConnected and sc.connectedPartnerCoupling ~= nil then
                    local partner = sc.connectedPartnerCoupling
                    -- Resolve real vehicle: direct owner, or via chain terminus anchor
                    local vehicle, _ = self:_findCouplingOwner(partner)
                    local resolvedCoupling = partner
                    if vehicle == nil and partner.isChainTerminus and partner.chain ~= nil then
                        vehicle, _ = self:_findCouplingOwner(partner.chain.anchorCoupling)
                        resolvedCoupling = partner.chain.anchorCoupling
                    end
                    if vehicle ~= nil then
                        local vState = self:getVehicleState(vehicle)
                        local pumpOn
                        if self:isVehicleSelfPowered(vehicle) then
                            pumpOn = vState ~= nil and vState.pumpRunning == true
                        else
                            pumpOn = vehicle.getIsTurnedOn ~= nil and vehicle:getIsTurnedOn() or false
                        end
                        if self:isVehicleConduit(vehicle) then
                            local cabOpen = vState ~= nil and vState.valveOpen
                            local conduitActive = self.activeFlows[vehicle] ~= nil
                            local pumpOn
                            if self:isVehicleSelfPowered(vehicle) then
                                pumpOn = vState ~= nil and vState.pumpRunning == true
                            else
                                pumpOn = vehicle.getIsTurnedOn ~= nil and vehicle:getIsTurnedOn() or false
                            end
                            local isDestination = false
                            local dir = vState and vState.direction or SPS_DIRECTION_FILL
                            for _, vEntry in ipairs(self.registeredVehicles) do
                                if vEntry.vehicle == vehicle then
                                    for _, c in ipairs(vEntry.couplingEntries) do
                                        if c == resolvedCoupling then
                                            if (c.id == 2 and dir == SPS_DIRECTION_DISCHARGE) or
                                               (c.id == 1 and dir == SPS_DIRECTION_FILL) then
                                                isDestination = true
                                            end
                                            break
                                        end
                                    end
                                    break
                                end
                            end
                            shouldPlay = conduitActive and cabOpen and pumpOn and isDestination
                        elseif sc.valveOpen then
							local isDischarge = vState ~= nil and vState.direction == SPS_DIRECTION_DISCHARGE
							local dirOk
							if sc.flowDirection == "DISCHARGE" then dirOk = isDischarge
							elseif sc.flowDirection == "FILL" then dirOk = not isDischarge
							else dirOk = true end
						
							local tankerHasSlurry = false

							if vehicle ~= nil and resolvedCoupling ~= nil and vehicle.getFillUnitFillLevel ~= nil then
								local fillUnitIndex = resolvedCoupling.fillUnitIndex
								if fillUnitIndex ~= nil then
									-- a machine without that fill unit (a tank-less pump set up by an add-on) returns nil: no slurry
									tankerHasSlurry = (vehicle:getFillUnitFillLevel(fillUnitIndex) or 0)
									    > SlurryPipeManager.EFFECT_EMPTY_LITRES
								end
							end
							-- [SPS 1.0.1.8] William's rule (2026-09-25): an inlet effect shows
							-- ONLY while slurry is being UNLOADED into this store and only while
							-- the tanker still has slurry. Two changes:
							--   * direction comes from the RESOLVED flow (same resolver the
							--     chain branch and the arm use since 1.0.1.4/1.0.1.6), so a
							--     direct-pipe gravity drain now shows and a tanker FILLING
							--     from the store (undeclared flowDirection passed any
							--     direction before) no longer shows slurry pouring IN;
							--   * empty test uses EFFECT_EMPTY_LITRES, not an exact zero.
							if vState ~= nil then
								local flowDirD, flowScalarD = self:resolveCouplingFlow(
									vehicle, vState, pumpOn, tankerHasSlurry)
								shouldPlay = flowDirD == SPS_DIRECTION_DISCHARGE and flowScalarD > 0
									and dirOk and tankerHasSlurry
							end
						end
                    end
                end
                -- Chain anchor path: this store coupling is a chain anchor (sc.isConnected=false).
                -- Walk all chain terminus entries to find one whose chain is anchored at this store.
                -- That terminus connects to whatever is on the other side (tanker or pump coupling).
                if not shouldPlay then
                    for _, ct in ipairs(self.chainTerminusEntries) do
                        if ct.chain ~= nil and ct.chain.anchorCoupling == sc then
                            -- This chain is anchored at this store coupling.
                            if ct.isConnected and ct.connectedPartnerCoupling ~= nil then
                                local partner = ct.connectedPartnerCoupling
                                -- Resolve real vehicle — partner may itself be a chain terminus
                                local vehicle2, _ = self:_findCouplingOwner(partner)
                                local resolvedC = partner
                                if vehicle2 == nil and partner.isChainTerminus and partner.chain ~= nil then
                                    vehicle2, _ = self:_findCouplingOwner(partner.chain.anchorCoupling)
                                    resolvedC = partner.chain.anchorCoupling
                                end
                                if vehicle2 ~= nil then
                                    local vState2 = self:getVehicleState(vehicle2)
                                    if self:isVehicleConduit(vehicle2) then
                                        local conduitActive2 = self.activeFlows[vehicle2] ~= nil
                                        local cabOpen2 = vState2 ~= nil and vState2.valveOpen
                                        local pumpOn2
                                        if self:isVehicleSelfPowered(vehicle2) then
                                            pumpOn2 = vState2 ~= nil and vState2.pumpRunning == true
                                        else
                                            pumpOn2 = vehicle2.getIsTurnedOn ~= nil and vehicle2:getIsTurnedOn() or false
                                        end
                                        local isDestination2 = false
                                        local dir2 = vState2 and vState2.direction or SPS_DIRECTION_FILL
                                        for _, vEntry2 in ipairs(self.registeredVehicles) do
                                            if vEntry2.vehicle == vehicle2 then
                                                for _, c2 in ipairs(vEntry2.couplingEntries) do
                                                    if c2 == resolvedC then
                                                        if (c2.id == 2 and dir2 == SPS_DIRECTION_DISCHARGE) or
                                                           (c2.id == 1 and dir2 == SPS_DIRECTION_FILL) then
                                                            isDestination2 = true
                                                        end
                                                        break
                                                    end
                                                end
                                                break
                                            end
                                        end
                                        if conduitActive2 and cabOpen2 and pumpOn2 and isDestination2 then
                                            shouldPlay = true
                                        end
                                    else
                                        local valveOpen2 = resolvedC.valveOpen == true
                                        local pumpOn2b
                                        if self:isVehicleSelfPowered(vehicle2) then
                                            pumpOn2b = vState2 ~= nil and vState2.pumpRunning == true
                                        else
                                            pumpOn2b = vehicle2.getIsTurnedOn ~= nil and vehicle2:getIsTurnedOn() or false
                                        end
                                        local isDischarge2 = vState2 ~= nil and vState2.direction == SPS_DIRECTION_DISCHARGE
                                        local dirOk2
                                        if sc.flowDirection == "DISCHARGE" then dirOk2 = isDischarge2
                                        elseif sc.flowDirection == "FILL" then dirOk2 = not isDischarge2
                                        else dirOk2 = true end
                                        
                                        local tankerHasSlurry2 = false
                                        if vehicle2 ~= nil and resolvedC ~= nil and vehicle2.getFillUnitFillLevel ~= nil then
                                            local fillUnitIndex2 = resolvedC.fillUnitIndex
                                            if fillUnitIndex2 ~= nil then
                                                tankerHasSlurry2 = vehicle2:getFillUnitFillLevel(fillUnitIndex2)
                                                    > SlurryPipeManager.EFFECT_EMPTY_LITRES
                                            end
                                        end
                                        
                                        -- [SPS 1.0.1.6] Gravity-aware: ask the SAME resolver
                                        -- the flow uses instead of demanding a running pump +
                                        -- built pressure. resolveCouplingFlow returns the
                                        -- gravity drain (pump off, pressure spent, content
                                        -- left), so the store's pipe effect now plays whenever
                                        -- slurry actually arrives — pumped, pressure-driven or
                                        -- gravity/head-driven. Same fix the ARM effect got in
                                        -- 1.0.1.4; this store-coupling gate was missed then.
                                        if vState2 ~= nil then
                                            local flowDir2, flowScalar2 = self:resolveCouplingFlow(
                                                vehicle2, vState2, pumpOn2b, tankerHasSlurry2)
                                            -- [SPS 1.0.1.8] DISCHARGE only (William's rule, see the
                                            -- direct branch above): no inlet effect while the tanker
                                            -- fills from this store through the chain.
                                            if flowDir2 == SPS_DIRECTION_DISCHARGE and flowScalar2 > 0
                                            and valveOpen2 and dirOk2 and tankerHasSlurry2 then
                                                shouldPlay = true
                                            end
                                        end
                                    end
                                end
                            end
                            if shouldPlay then break end
                        end
                    end
                end
                -- [SPS 1.0.2.2] A mover the checks above cannot see (an add-on pump with no tank that delivers through
                -- addToSource) stamps the store coupling it is pouring into with g_time; the inlet shows while that is fresh.
                if not shouldPlay and sc.inflowMarkTime ~= nil and (g_time or 0) - sc.inflowMarkTime < 300 then
                    shouldPlay = true
                end
                if shouldPlay then
                    if not sc.effectPlaying then
                        g_effectManager:startEffects(sc.pipeEffects)
                        local pe = sc.pipeEffects[1]
                        if pe ~= nil and pe.setDistance ~= nil then
                            pe:setDistance(sc.inletDistance or 1.5)
                            setVisibility(pe.node, true)
                        end
                        sc.effectPlaying = true
                    end
                else
                    if sc.effectPlaying then
                        g_effectManager:stopEffects(sc.pipeEffects)
                        sc.effectPlaying = false
                    end
                end
            end
        end
        end  -- Close if pEntry.storeCouplings ~= nil
    end
 
    -- Resolve vehicle sources (retry each tick until ready)
    for _, vEntry in ipairs(self.registeredVehicles) do
        if vEntry.sourceEntry == nil and vEntry.vehicle.spec_fillUnit ~= nil then
            self:resolveVehicleSource(vEntry.vehicle)
        end
    end
 
    -- Arm detection every 3 ticks
    self:tickBootDeform(dt)
    if self.tickDrawbarSuspension ~= nil then self:tickDrawbarSuspension(dt) end   -- [SPS 1.0.2.0]
    if self.tickSpreadPressure ~= nil then self:tickSpreadPressure(dt) end   -- [SPS 1.0.2.0] HVP spreading back pressure (every machine)
    if self.tickGauges ~= nil then self:tickGauges(dt) end   -- [SPS 1.0.2.0] pressure gauge needles (visual)
    self:tickPumpMixerValves()
    self:tickValveAnimations()
    self:tickBootPortAnimations()
    self.armDetectTick = (self.armDetectTick or 0) + 1
    if self.armDetectTick >= 3 then
        self.armDetectTick = 0
        for _, entry in ipairs(self.registeredVehicles) do
            for _, arm in ipairs(entry.armEntries) do
                self:detectArmConnection(entry.vehicle, entry, arm)
            end
        end
    end
 
    -- Hydraulic head equalisation between directly-coupled tankers. Runs before
    -- the flow sessions below so the _equaliseActive flag it sets is fresh when
    -- tickFlow -> resolveCouplingFlow reads it this frame. Server-only + throttled.
    self:updateLevelEqualise(dt)

    -- Sync sessions with valve state
    -- Arms: session when cab valve open
    -- Couplings: session when coupling manual valve open (state.valveOpen not used)
    for _, entry in ipairs(self.registeredVehicles) do
        local vehicle         = entry.vehicle
        local cabValveOpen    = entry.state ~= nil and entry.state.valveOpen or false
        local hasCouplingFlow = self:hasActiveCouplingConnection(vehicle)
        local needsSession    = cabValveOpen or hasCouplingFlow
        
        if needsSession then
            if self.activeFlows[vehicle] == nil then
                local session = self:buildFlowSession(vehicle)
                if session ~= nil then
                    self.activeFlows[vehicle] = session
                else
                end
            end
        else
            if self.activeFlows[vehicle] ~= nil then
                self:stopFlow(vehicle)
            end
        end
    end
 
    for vehicle, session in pairs(self.activeFlows) do
        self:tickFlow(session, dt)
    end
 
    -- Update pipe bezier visuals each tick
    if g_spsPipeVisual ~= nil then
        for pipeId, pipeData in pairs(self.activePipes) do
            if pipeData.couplingA.mountNode ~= nil and pipeData.couplingB.mountNode ~= nil then
                g_spsPipeVisual:updatePipe(pipeData.inst)
            end
        end
    end
 
    -- Auto-disconnect couplings when vehicle moves beyond maxPipeLength.
    -- Runs every 10 ticks server-side only.
    if g_server ~= nil then
        self._distCheckTick = (self._distCheckTick or 0) + 1
        if self._distCheckTick >= 10 then
            self._distCheckTick = 0
            self._distCheckRan = (self._distCheckRan or 0) + 1
            if self._distCheckRan <= 3 then
            end
            for _, entry in ipairs(self.registeredVehicles) do
                for _, coupling in ipairs(entry.couplingEntries) do
                    -- [SPS 1.0.1.8] PHYSICAL pipes have their own overstretch rule per pipe (SPSHoseItem:spsUpdateEnds);
                    -- a chain of three 4 m pipes legitimately spans 12 m, far beyond the original reach.
                    if coupling.isConnected and coupling.mountNode ~= nil and coupling.physPipe == nil then
                        local partner = coupling.connectedPartnerCoupling
                        if partner ~= nil and partner.mountNode ~= nil then
                            if entityExists(coupling.mountNode) and entityExists(partner.mountNode) then
                                local ax, ay, az = getWorldTranslation(coupling.mountNode)
                                local bx, by, bz = getWorldTranslation(partner.mountNode)
                                local dist = MathUtil.vector3Length(ax - bx, ay - by, az - bz)
                                if dist > SPS_AUTODISCONNECT_DIST then
                                    self:_forceDisconnect(entry.vehicle, coupling)
                                end
                            end
                        end
                    end
                end
            end
        end
    end
 
    -- [SPS PERF] Chain updates run in the ALL-peers loop earlier in this
    -- function (before the client early-return); a second server-side pass here
    -- double-updated the live-lay segment every tick, so it was removed.
end

-- ---------------------------------------------------------------------------
-- Store-item SPS tagging
--
-- Appends a short marker to the display name of every store item that is
-- SPS-compatible, so the shop tile and detail panel read e.g. "Supercis 800 SPS".
-- Compatibility is resolved exactly the way live vehicles/placeables are: the
-- four find*Config* functions above are reused via a lightweight shim carrying
-- only `configFileName` (the single field they read). That covers slurry AND
-- sprayer, manifest matches AND embedded <slurryPipeSystem>/<sprayerPipeSystem>.
--
-- Timing: store items are built during the base StoreManager:loadMapData, which
-- runs before this mod's loadMap. The config maps therefore do not exist at
-- addItem time, so tagging cannot happen there. Instead tagSPSStoreItems() is
-- called once from SPSMod:loadMap after the config maps are populated. Store
-- item names are read from storeItem.name at display time, so mutating the field
-- once here is sufficient for both the tile and the detail view.
-- ---------------------------------------------------------------------------
SlurryPipeManager.STORE_TAG = " SPS"   -- appended suffix; change here to restyle

-- Returns true if the given store item's config file is SPS-compatible.
-- storeItem.xmlFilename is the same full config path Giants reports as
-- vehicle/placeable.configFileName, so the existing tail-match + embedded logic
-- applies unchanged via the shim.
function SlurryPipeManager:isStoreItemSPS(storeItem)
    if storeItem == nil or storeItem.xmlFilename == nil then return false end
    local shim = { configFileName = storeItem.xmlFilename }

    if storeItem.species == StoreSpecies.VEHICLE then
        if self:findVehicleConfigForVehicle(shim) ~= nil then return true end
        if self:findSprayerVehicleConfigForVehicle(shim) ~= nil then return true end
        -- [SPS 1.0.2.0] water / milk trailers (MKS 8, MKS 32: <liquidVehicleConfigs>) were never tagged (William 2026-11-03)
        if self.findLiquidLaneVehicleConfigForVehicle ~= nil and self:findLiquidLaneVehicleConfigForVehicle(shim) ~= nil then return true end
    elseif storeItem.species == StoreSpecies.PLACEABLE then
        if self:findPlaceableConfigForPlaceable(shim) ~= nil then return true end
        if self:findSprayerPlaceableConfigForPlaceable(shim) ~= nil then return true end
        if self.findLiquidLanePlaceableConfigForPlaceable ~= nil and self:findLiquidLanePlaceableConfigForPlaceable(shim) ~= nil then return true end
    end
    return false
end

-- One-shot pass over the loaded store items, appending STORE_TAG to the name of
-- every SPS-compatible item. Idempotent: an item already carrying the tag is
-- skipped, so a re-run (e.g. store reload) never stacks duplicate suffixes.
function SlurryPipeManager:tagSPSStoreItems()
    if g_storeManager == nil then return end
    local items = g_storeManager:getItems()
    if items == nil then return end

    local tag    = SlurryPipeManager.STORE_TAG
    local tagLen = #tag
    local tagged = 0
    for i = 1, #items do
        local storeItem = items[i]
        if storeItem ~= nil and storeItem.name ~= nil then
            local alreadyTagged = string.sub(storeItem.name, -tagLen) == tag
            if not alreadyTagged and self:isStoreItemSPS(storeItem) then
                storeItem.name = storeItem.name .. tag
                tagged = tagged + 1
            end
        end
    end
    SlurryPipeManager.log("tagSPSStoreItems: tagged %d store item(s)", tagged)
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.0] "Anything set up to work with SPS shows in the SPS brand, even a player's mod" (William 2026-11-03).
-- A store item has ONE brandIndex, so instead of re-branding (which would pull a Kotte tanker off the Kotte tile) the
-- shop's brand query is extended: when the SPS brand tile is opened, every SPS-compatible vehicle (same test as the
-- " SPS" name tag) is listed alongside the items that carry brand SPS themselves. Their own brand tiles are untouched.
-- The base game lists VEHICLE / HANDTOOL species on brand tiles, never placeables - same here.
-- ---------------------------------------------------------------------------
SlurryPipeManager.BRAND_NAME = "SPS"
SlurryPipeManager.PACK_NAME  = "SPSPIPES"   -- modDesc <storePack name="SPSPIPES"> (addPackItem looks the name up as written)

function SlurryPipeManager.installShopBrandHook()
    if SlurryPipeManager._shopBrandHooked or ShopController == nil or ShopController.getItemsByBrand == nil then return end
    SlurryPipeManager._shopBrandHooked = true
    ShopController.getItemsByBrand = Utils.overwrittenFunction(ShopController.getItemsByBrand, function(shop, superFunc, brandId)
        local items = superFunc(shop, brandId)
        local mgr = g_slurryPipeManager
        if mgr == nil or g_brandManager == nil or g_storeManager == nil then return items end
        local spsBrand = g_brandManager:getBrandByName(SlurryPipeManager.BRAND_NAME)
        if spsBrand == nil or spsBrand.index ~= brandId then return items end
        local have = {}
        for _, d in ipairs(items) do if d.storeItem ~= nil then have[d.storeItem] = true end end
        local added = 0
        for _, storeItem in pairs(g_storeManager:getItems()) do
            if not have[storeItem] and storeItem.showInStore and not storeItem.isBundleItem
               and (storeItem.species == StoreSpecies.VEHICLE or storeItem.species == StoreSpecies.HANDTOOL)
               and (storeItem.extraContentId == nil or g_extraContentSystem == nil or g_extraContentSystem:getIsItemIdUnlocked(storeItem.extraContentId))
               and mgr:isStoreItemSPS(storeItem) then
                table.insert(items, shop:makeDisplayItem(storeItem))
                added = added + 1
            end
        end
        SlurryPipeManager.log("shop brand SPS: %d own + %d SPS-compatible item(s)", #items - added, added)
        return items
    end)
end

-- The "SPS Slurry Kit" store pack (shop > Packs) lists every SPS-compatible vehicle too, base game and other mods
-- included - packs resolve items by xmlFilename, which is what the store item carries. Once, after tagging.
function SlurryPipeManager:syncSPSStorePack()
    if g_storeManager == nil or g_storeManager.getPackItems == nil or g_storeManager.addPackItem == nil then return end
    local packItems = g_storeManager:getPackItems(SlurryPipeManager.PACK_NAME)
    if packItems == nil then
        SlurryPipeManager.log("syncSPSStorePack: pack '%s' not found", SlurryPipeManager.PACK_NAME)
        return
    end
    local have = {}
    for _, fn in ipairs(packItems) do have[fn] = true end
    local added = 0
    for _, storeItem in pairs(g_storeManager:getItems()) do
        if storeItem.xmlFilename ~= nil and not have[storeItem.xmlFilename] and storeItem.showInStore and not storeItem.isBundleItem
           and storeItem.species == StoreSpecies.VEHICLE and self:isStoreItemSPS(storeItem) then
            g_storeManager:addPackItem(SlurryPipeManager.PACK_NAME, storeItem.xmlFilename)
            have[storeItem.xmlFilename] = true
            added = added + 1
        end
    end
    SlurryPipeManager.log("syncSPSStorePack: %d vehicle(s) added to the %s pack", added, SlurryPipeManager.PACK_NAME)
end
