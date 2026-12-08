-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
-- Version: 1.0.2.1

-- SPSM_Dosing.lua
-- [SPS 1.0.2.1] DOSING BOWSER (William 2026-11-18): a water bowser that carries chemical IBCs and mixes on the way out.
--
-- Config: role="..." on a <liquidPipeCoupling> of a vehicle <liquidPipeSystem>. A vehicle with at least one role is a
-- dosing vehicle; every one of its fittings then needs a role.
--   role="CHEM"   an IBC line. A bought pipe from this fitting to an IBC's sprayer coupler makes a DOSE LINK (below) - never a
--                 flow connection of its own. The fitting's ball valve (R at the fitting) turns that IBC on / off.
--   role="WATER"  water IN only (tanker to bowser, a sprayer-system placeable's water). The one exception is a washout
--                 station: there the same fitting also drains the tank.
--   role="OUT"    to a sprayer vehicle only, bowser -> sprayer only. The sprayer's own B / Y run the flow, as with every
--                 tanker on a sprayer (SPSM_PhysPipes _physEvaluateChain, the lane bridge).
--
-- The chemical never enters the bowser tank. What the sprayer gets through the OUT fitting is the SOURCE chosen at the
-- control node (William 2026-12-07: "select if we want to pull from an ibc or from water and from both"; Shift+Y cycles,
-- the prompt names it, saved + synced):
--   * Water (default)      plain water out of the tank, the normal bridge flow. IBC valves are ignored.
--   * IBC n: <contents>    that IBC alone, as it is, no tank water. Its line valve must be open.
--   * Auto mix: <chemical> concentrate from the IBCs + water from the tank at the "Chem mix ratio" setting. Every OPEN
--     IBC of that chemical gives the same litres, whatever its level; when one runs dry the other carries on. Two
--     different chemicals on the two lines = two Auto entries, one per chemical. In Auto the IBC always counts as
--     concentrate (William 2026-11-18), whatever it was bought as.
--   A source that cannot deliver (valve shut, IBC gone / empty) STOPS the fill with a warning - it never falls back
--   to water. The line valves are free of each other (the old one-chemical interlock went with the selector).
--
-- PHYSICAL pipe mode: the links are made and broken by the plug events, on every peer - nothing extra is sent or
-- saved: the pipes save their plugged ends, the fittings their valves. The dose runs on the server.
-- ORIGINAL pipe mode (William 2026-12-07, bottom of this file): R at each fitting connects / disconnects it. An IBC line
-- takes the nearest free IBC in reach: a drawn hose + a dose link (link.orig), the line valve opens with the hose and
-- shuts when it comes off. Those links have their own event, join state and savegame entry.
-- A dose link does NOT set isConnected on either coupling: every "first connected fitting" reader of the lane code
-- (control node, B / Y, bridge) keeps seeing only the WATER / OUT fitting.

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSM_Dosing 1.0.2.1 loaded") end

SPS_DOSE_TAG        = "[SPS DOSE]"
SPS_DOSE_ROLE_CHEM  = "CHEM"
SPS_DOSE_ROLE_WATER = "WATER"
SPS_DOSE_ROLE_OUT   = "OUT"
SPS_DOSE_SRC_WATER  = 0
SPS_DOSE_SRC_IBC    = 1
SPS_DOSE_SRC_AUTO   = 2

local DOSE_ROLES = { CHEM = true, WATER = true, OUT = true }
local WARN_MS    = 4000

local function doseLog(fmt, ...)
    if SPSDebugConfig ~= nil and SPSDebugConfig.isOn("SPSM_Dosing") then
        print(SPS_DOSE_TAG .. " " .. string.format(fmt, ...))
    end
end

local function ftName(ft)
    return (ft ~= nil and g_fillTypeManager ~= nil and g_fillTypeManager:getFillTypeNameByIndex(ft)) or "?"
end

local function cfgName(o)
    return tostring(o ~= nil and o.configFileName or nil)
end

-- throttled on-screen warning (the dose runs on the server: single player / the host sees it)
local function doseWarn(owner, key)
    if owner == nil or g_currentMission == nil or g_currentMission.showBlinkingWarning == nil then return end
    local now = g_time or 0
    if owner._spsDoseWarnMs ~= nil and now - owner._spsDoseWarnMs < WARN_MS and owner._spsDoseWarnKey == key then return end
    owner._spsDoseWarnMs, owner._spsDoseWarnKey = now, key
    g_currentMission:showBlinkingWarning(g_i18n:getText(key), 2500)
end

-- "CHEM" / "WATER" / "OUT", nil for none; unknown values are named in the log and ignored
function SlurryPipeManager.doseParseRole(str, ownerLabel, couplingId)
    if str == nil or str == "" then return nil end
    local up = str:upper()
    if DOSE_ROLES[up] then return up end
    print(string.format("%s WARNING: unknown role '%s' on %s coupling id=%s (CHEM / WATER / OUT) - ignored",
        SPS_DOSE_TAG, tostring(str), tostring(ownerLabel), tostring(couplingId)))
    return nil
end

-- Called once per vehicle after its couplings are parsed: numbers the CHEM fittings, flags the entry.
function SlurryPipeManager:doseSetupVehicle(entry)
    if entry == nil then return end
    local n, any, missing = 0, false, 0
    for _, c in ipairs(entry.couplings or {}) do
        if c.doseRole ~= nil then
            any = true
            if c.doseRole == SPS_DOSE_ROLE_CHEM then n = n + 1; c.doseIndex = n end
        else
            missing = missing + 1
        end
    end
    if not any then return end
    entry.dosing = { chemCount = n, source = { mode = SPS_DOSE_SRC_WATER } }
    if self._doseApplyPendingSource ~= nil then self:_doseApplyPendingSource(entry) end
    if missing > 0 then
        print(string.format("%s WARNING: %s has role=... on some fittings but not on %d other(s) - give every fitting a role",
            SPS_DOSE_TAG, cfgName(entry.object), missing))
    end
    spsInfo(string.format("%s %s is a dosing bowser: %d IBC line(s)", SPS_DOSE_TAG, cfgName(entry.object), n))
end

function SlurryPipeManager:isDosingVehicle(vehicle)
    local entry = vehicle ~= nil and self.getLiquidLaneVehicleEntry ~= nil and self:getLiquidLaneVehicleEntry(vehicle) or nil
    return entry ~= nil and entry.dosing ~= nil
end

-- an IBC / source vehicle's sprayer coupler (registerSprayerSourceVehicle): a vehicle-owned source with its own fill unit
local function isIbcCoupling(c)
    return c ~= nil and c.isSprayerCoupling == true and c.placeable == nil and c.sourceEntry ~= nil
        and c.sourceEntry.vehicle ~= nil and c.sourceEntry.fillUnitIndex ~= nil
end

-- ---------------------------------------------------------------------------
-- Links
-- ---------------------------------------------------------------------------
function SlurryPipeManager:_doseMakeLink(cL, cS, orig)
    cL.doseLink   = { coupling = cS, ibc = cS.sourceEntry.vehicle, orig = orig == true }
    cS.doseLinkOf = cL
    -- ORIGINAL mode: the drawn 80 mm hose, bowser fitting -> IBC coupler (as applySprayerConnect draws an IBC's hose)
    local vis = g_spsLiquidLanePipeVisual
    if orig == true and vis ~= nil and vis:isReady() then
        cL.doseLink.pipeInst = vis:createPipe(cL.outNode or cL.mountNode, cS.inNode or cS.mountNode, "water")
    end
    print(string.format("%s IBC line %s of %s linked to %s (valve %s)", SPS_DOSE_TAG, tostring(cL.doseIndex), cfgName(cL.object),
        cfgName(cS.sourceEntry.vehicle), cL.ballValveOpen and "open" or "closed"))
end

-- either side of a link; true when one was dropped
function SlurryPipeManager:_doseBreakLink(c, why)
    if c == nil then return false end
    local cL = c.doseLink ~= nil and c or c.doseLinkOf
    if cL == nil or cL.doseLink == nil then
        c.doseLinkOf = nil
        return false
    end
    local cS = cL.doseLink.coupling
    if cL.doseLink.pipeInst ~= nil and g_spsLiquidLanePipeVisual ~= nil then
        g_spsLiquidLanePipeVisual:destroyPipe(cL.doseLink.pipeInst)
    end
    cL.doseLink = nil
    if cS ~= nil then cS.doseLinkOf = nil end
    print(string.format("%s IBC line %s of %s unlinked (%s)", SPS_DOSE_TAG, tostring(cL.doseIndex), cfgName(cL.object), tostring(why or "pipe unplugged")))
    return true
end

-- the link of a CHEM fitting while it still stands (both ends plugged, the IBC alive); a dead one is dropped
function SlurryPipeManager:_doseValidLink(cL)
    local link = cL ~= nil and cL.doseLink or nil
    if link == nil then return nil end
    local cS, ibc = link.coupling, link.ibc
    local alive = cS ~= nil and ibc ~= nil and (link.orig == true or (cL.physPipe ~= nil and cS.physPipe ~= nil))
        and ibc.rootNode ~= nil and entityExists(ibc.rootNode) and ibc.getFillUnitFillLevel ~= nil
    if not alive then
        self:_doseBreakLink(cL, "pipe end off or IBC gone")
        -- [SPS 1.0.2.1] the IBC is gone (emptied and removed - William's test 2026-11-18 12:37): its line valve shuts, or the
        -- open fitting with a loose pipe end would pour the bowser's water on the ground (SPSM_Leaks)
        if g_server ~= nil and cL.ballValveOpen and self.applyLaneFittingValve ~= nil then
            self:applyLaneFittingValve(cL, false)
            if SPSLaneFittingValveEvent ~= nil and cL.object ~= nil then SPSLaneFittingValveEvent.sendEvent(cL.object, cL.id, false) end
        end
        return nil
    end
    return link
end

-- ---------------------------------------------------------------------------
-- Chain hook (SPSM_PhysPipes _physEvaluateChain, before anything else). Returns handled, connected:
--   handled = false : not a dosing fitting, or a pairing the normal code makes (WATER / OUT) - carry on;
--   handled = true  : decided here (connected = a dose link was made).
-- ---------------------------------------------------------------------------
function SlurryPipeManager:_doseEvaluateChain(cA, cB, milkChain)
    if cA == nil or cB == nil then return false, false end
    if cA.doseLink ~= nil or cA.doseLinkOf ~= nil or cB.doseLink ~= nil or cB.doseLinkOf ~= nil then
        -- already linked: both must still be each other's partner, anything else is a stale flag
        if (cA.doseLink ~= nil and cA.doseLink.coupling == cB) or (cB.doseLink ~= nil and cB.doseLink.coupling == cA) then
            return true, false
        end
        self:_doseBreakLink(cA, "stale link at chain evaluation"); self:_doseBreakLink(cB, "stale link at chain evaluation")
    end
    local aRole = cA.isLiquidLane and cA.isVehicleSide and cA.doseRole or nil
    local bRole = cB.isLiquidLane and cB.isVehicleSide and cB.doseRole or nil
    if aRole == nil and bRole == nil then return false, false end
    if aRole ~= nil and bRole ~= nil then
        print(string.format("%s pipe joins two dosing bowsers (%s + %s) - no connection", SPS_DOSE_TAG, cfgName(cA.object), cfgName(cB.object)))
        return true, false
    end
    local cL, other, role = cA, cB, aRole
    if aRole == nil then cL, other, role = cB, cA, bRole end
    local function refuse(why)
        print(string.format("%s %s fitting id=%s (%s): %s - no connection", SPS_DOSE_TAG, cfgName(cL.object), tostring(cL.id), role, why))
        return true, false
    end
    if milkChain then return refuse("the chain holds a milk hose") end

    if role == SPS_DOSE_ROLE_CHEM then
        if not isIbcCoupling(other) then return refuse("an IBC line only takes an IBC") end
        if other.isConnected then return refuse("that IBC is already connected") end
        self:_doseMakeLink(cL, other)
        return true, true
    end

    -- WATER / OUT are the vehicle's one flow connection at a time (the lane code runs a single connection per vehicle)
    local entry = self:getLiquidLaneVehicleEntry(cL.object)
    for _, c in ipairs(entry ~= nil and entry.couplings or {}) do
        if c ~= cL and c.isConnected then
            return refuse(string.format("fitting id=%s is in use - one of water in / sprayer out at a time", tostring(c.id)))
        end
    end
    if role == SPS_DOSE_ROLE_OUT then
        -- a sprayer VEHICLE (a sprayer coupler that is neither a placeable's nor an IBC's)
        if other.isSprayerCoupling and other.placeable == nil and not isIbcCoupling(other) then
            return false, false
        end
        return refuse("the outlet only feeds a sprayer")
    end
    -- WATER: another tanker's liquid connector, or a sprayer-system placeable (washout station / water point)
    if other.isLiquidLane and other.isVehicleSide then return false, false end
    if other.isSprayerCoupling and other.placeable ~= nil then return false, false end
    return refuse("the water inlet takes a tanker or a washout station / water point")
end

-- ---------------------------------------------------------------------------
-- IBC contents + the source selector
-- ---------------------------------------------------------------------------
local function ibcContent(link)
    local ibc, fui = link.ibc, link.coupling.sourceEntry.fillUnitIndex
    local lvl = ibc:getFillUnitFillLevel(fui) or 0
    local ft  = ibc:getFillUnitFillType(fui)
    if lvl <= 0.001 or ft == nil or ft == FillType.UNKNOWN then return nil, 0, fui end
    return ft, lvl, fui
end

local function baseOf(ft)
    if ft == nil then return nil end
    return (SPSChemMix ~= nil and SPSChemMix.concToBase ~= nil and SPSChemMix.concToBase[ft]) or ft
end

local function ftTitle(ft)
    local desc = ft ~= nil and g_fillTypeManager ~= nil and g_fillTypeManager:getFillTypeByIndex(ft) or nil
    return (desc ~= nil and desc.title) or ftName(ft)
end

-- every IBC on a line that holds something, in fitting order (valve open or not)
function SlurryPipeManager:_doseLinkedIbcs(entry)
    local list = {}
    for _, c in ipairs(entry ~= nil and entry.couplings or {}) do
        if c.doseRole == SPS_DOSE_ROLE_CHEM then
            local link = self:_doseValidLink(c)
            if link ~= nil then
                local ft, lvl, fui = ibcContent(link)
                if ft ~= nil then
                    list[#list + 1] = { c = c, ibc = link.ibc, fui = fui, ft = ft, base = baseOf(ft), level = lvl, src = link.coupling.sourceEntry }
                end
            end
        end
    end
    return list
end

-- the chemical an Auto selection stands for right now: the chosen one while an IBC of it is on a line, else the first line's
local function autoBase(src, ibcs)
    for _, l in ipairs(ibcs) do if l.base == src.base then return l.base end end
    return ibcs[1] ~= nil and ibcs[1].base or nil
end

-- what Shift+Y steps through: Water, each IBC that holds something, one Auto per chemical on the lines
function SlurryPipeManager:doseSourceOptions(entry)
    local ibcs = self:_doseLinkedIbcs(entry)
    local opts, seen = { { mode = SPS_DOSE_SRC_WATER } }, {}
    for _, l in ipairs(ibcs) do opts[#opts + 1] = { mode = SPS_DOSE_SRC_IBC, index = l.c.doseIndex } end
    for _, l in ipairs(ibcs) do
        if not seen[l.base] then
            seen[l.base] = true
            opts[#opts + 1] = { mode = SPS_DOSE_SRC_AUTO, base = l.base }
        end
    end
    return opts, ibcs
end

-- "Water" / "IBC 1: Herbicide" / "Auto mix: Liquid fertiliser + water" for the vehicle's current selection
function SlurryPipeManager:doseSourceLabel(vehicle)
    local entry = self:getLiquidLaneVehicleEntry(vehicle)
    if entry == nil or entry.dosing == nil then return nil end
    local src = entry.dosing.source
    if src.mode == SPS_DOSE_SRC_WATER then return g_i18n:getText("sps_doseSrcWater") end
    local ibcs = self:_doseLinkedIbcs(entry)
    if src.mode == SPS_DOSE_SRC_IBC then
        local what = g_i18n:getText("sps_doseNotConnected")
        for _, l in ipairs(ibcs) do if l.c.doseIndex == src.index then what = ftTitle(l.ft) break end end
        return string.format(g_i18n:getText("sps_doseSrcIbc"), src.index or 0, what)
    end
    local base = autoBase(src, ibcs)
    if base == nil then return g_i18n:getText("sps_doseSrcAutoNone") end
    return string.format(g_i18n:getText("sps_doseSrcAuto"), ftTitle(base))
end

-- on every peer (event / savegame / join). base = a fill type index, nil / 0 = none
function SlurryPipeManager:applyDoseSource(vehicle, mode, index, base)
    local entry = vehicle ~= nil and self:getLiquidLaneVehicleEntry(vehicle) or nil
    if entry == nil or entry.dosing == nil then return false end
    if mode ~= SPS_DOSE_SRC_IBC and mode ~= SPS_DOSE_SRC_AUTO then mode = SPS_DOSE_SRC_WATER end
    if base == 0 then base = nil end
    entry.dosing.source = { mode = mode, index = mode == SPS_DOSE_SRC_IBC and (index or 1) or nil, base = mode == SPS_DOSE_SRC_AUTO and base or nil }
    doseLog("%s source = %s%s", cfgName(vehicle), mode == SPS_DOSE_SRC_WATER and "WATER" or (mode == SPS_DOSE_SRC_IBC and "IBC " or "AUTO "),
        mode == SPS_DOSE_SRC_IBC and tostring(index) or (mode == SPS_DOSE_SRC_AUTO and ftName(base) or ""))
    return true
end

-- Shift+Y at the control node: the next source
function SlurryPipeManager:onDoseNextSource(vehicle)
    local entry = self:getLiquidLaneVehicleEntry(vehicle)
    if entry == nil or entry.dosing == nil then return end
    local opts, ibcs = self:doseSourceOptions(entry)
    local src, cur = entry.dosing.source, 0
    local curBase = src.mode == SPS_DOSE_SRC_AUTO and autoBase(src, ibcs) or nil
    for i, o in ipairs(opts) do
        if o.mode == src.mode and (o.mode == SPS_DOSE_SRC_WATER or (o.mode == SPS_DOSE_SRC_IBC and o.index == src.index)
            or (o.mode == SPS_DOSE_SRC_AUTO and o.base == curBase)) then
            cur = i
            break
        end
    end
    local nxt = opts[(cur % #opts) + 1]
    if g_server ~= nil then self:applyDoseSource(vehicle, nxt.mode, nxt.index, nxt.base) end
    SPSDoseSourceEvent.sendEvent(vehicle, nxt.mode, nxt.index, nxt.base)
end

-- ---------------------------------------------------------------------------
-- Selector: MP event, join state, savegame (by the first fitting's position, like the tank selections)
-- ---------------------------------------------------------------------------
SPSDoseSourceEvent = {}
SPSDoseSourceEvent_mt = Class(SPSDoseSourceEvent, Event)
InitEventClass(SPSDoseSourceEvent, "SPSDoseSourceEvent")

function SPSDoseSourceEvent.emptyNew()
    return Event.new(SPSDoseSourceEvent_mt)
end

function SPSDoseSourceEvent.new(object, mode, index, base)
    local self = SPSDoseSourceEvent.emptyNew()
    self.object, self.mode, self.index, self.base = object, mode or 0, index or 0, base or 0
    return self
end

function SPSDoseSourceEvent:readStream(streamId, connection)
    self.object = NetworkUtil.readNodeObject(streamId)
    self.mode   = streamReadUIntN(streamId, 2)
    self.index  = streamReadUIntN(streamId, 4)
    self.base   = streamReadUIntN(streamId, FillTypeManager.SEND_NUM_BITS)
    self:run(connection)
end

function SPSDoseSourceEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.object)
    streamWriteUIntN(streamId, self.mode or 0, 2)
    streamWriteUIntN(streamId, self.index or 0, 4)
    streamWriteUIntN(streamId, self.base or 0, FillTypeManager.SEND_NUM_BITS)
end

function SPSDoseSourceEvent:run(connection)
    local ok = g_slurryPipeManager ~= nil and g_slurryPipeManager:applyDoseSource(self.object, self.mode, self.index, self.base)
    if not connection:getIsServer() and ok then
        g_server:broadcastEvent(SPSDoseSourceEvent.new(self.object, self.mode, self.index, self.base), nil, nil, self.object, nil, nil, true)
    end
end

function SPSDoseSourceEvent.sendEvent(object, mode, index, base)
    if g_server ~= nil then
        g_server:broadcastEvent(SPSDoseSourceEvent.new(object, mode, index, base), nil, nil, object, nil, nil, true)
    else
        g_client:getServerConnection():sendEvent(SPSDoseSourceEvent.new(object, mode, index, base))
    end
end

function SlurryPipeManager:doseSendJoinState(connection)
    for _, entry in ipairs(self.registeredLiquidLaneVehicles or {}) do   -- ORIGINAL mode IBC hoses
        for _, c in ipairs(entry.dosing ~= nil and entry.couplings or {}) do
            local link = c.doseLink
            if link ~= nil and link.orig and link.ibc ~= nil and link.coupling ~= nil and entry.object ~= nil then
                connection:sendEvent(SPSDoseLinkEvent.new(entry.object, c.id, link.ibc, link.coupling.id))
            end
        end
    end
    for _, entry in ipairs(self.registeredLiquidLaneVehicles or {}) do
        local src = entry.dosing ~= nil and entry.dosing.source or nil
        if src ~= nil and src.mode ~= SPS_DOSE_SRC_WATER and entry.object ~= nil then
            connection:sendEvent(SPSDoseSourceEvent.new(entry.object, src.mode, src.index, src.base))
        end
    end
end

local function doseSavePos(entry)
    local c = entry.couplings ~= nil and entry.couplings[1] or nil
    if c == nil or c.mountNode == nil or not entityExists(c.mountNode) then return nil end
    return getWorldTranslation(c.mountNode)
end

function SlurryPipeManager:doseSaveSources(xmlFile)
    local n = 0   -- ORIGINAL mode IBC hoses, by the two fittings' positions (as the lane connections are saved)
    for _, entry in ipairs(self.registeredLiquidLaneVehicles or {}) do
        for _, c in ipairs(entry.dosing ~= nil and entry.couplings or {}) do
            local link = c.doseLink
            local cS = link ~= nil and link.orig and link.coupling or nil
            if cS ~= nil and c.mountNode ~= nil and entityExists(c.mountNode) and cS.mountNode ~= nil and entityExists(cS.mountNode) then
                local ax, ay, az = getWorldTranslation(c.mountNode)
                local bx, by, bz = getWorldTranslation(cS.mountNode)
                local key = string.format("slurryPipeSystem.doseLinks.link(%d)", n)
                xmlFile:setFloat(key .. "#ax", ax); xmlFile:setFloat(key .. "#ay", ay); xmlFile:setFloat(key .. "#az", az)
                xmlFile:setFloat(key .. "#bx", bx); xmlFile:setFloat(key .. "#by", by); xmlFile:setFloat(key .. "#bz", bz)
                n = n + 1
            end
        end
    end
    local i = 0
    for _, entry in ipairs(self.registeredLiquidLaneVehicles or {}) do
        local src = entry.dosing ~= nil and entry.dosing.source or nil
        if src ~= nil and src.mode ~= SPS_DOSE_SRC_WATER then
            local x, y, z = doseSavePos(entry)
            if x ~= nil then
                local base = string.format("slurryPipeSystem.doseSources.source(%d)", i)
                xmlFile:setFloat(base .. "#x", x); xmlFile:setFloat(base .. "#y", y); xmlFile:setFloat(base .. "#z", z)
                xmlFile:setInt(base .. "#mode", src.mode)
                if src.index ~= nil then xmlFile:setInt(base .. "#ibc", src.index) end
                if src.base ~= nil then xmlFile:setString(base .. "#chemical", ftName(src.base)) end
                i = i + 1
            end
        end
    end
end

function SlurryPipeManager:doseLoadSources(xmlFile)
    self._pendingDoseLinks, self._pendingDoseLinksMs = {}, 0
    local n = 0
    while true do
        local key = string.format("slurryPipeSystem.doseLinks.link(%d)", n)
        if not xmlFile:hasProperty(key) then break end
        table.insert(self._pendingDoseLinks, {
            ax = xmlFile:getFloat(key .. "#ax", 0), ay = xmlFile:getFloat(key .. "#ay", 0), az = xmlFile:getFloat(key .. "#az", 0),
            bx = xmlFile:getFloat(key .. "#bx", 0), by = xmlFile:getFloat(key .. "#by", 0), bz = xmlFile:getFloat(key .. "#bz", 0),
        })
        n = n + 1
    end
    self._pendingDoseSources = {}
    local i = 0
    while true do
        local base = string.format("slurryPipeSystem.doseSources.source(%d)", i)
        if not xmlFile:hasProperty(base) then break end
        table.insert(self._pendingDoseSources, {
            x = xmlFile:getFloat(base .. "#x", 0), y = xmlFile:getFloat(base .. "#y", 0), z = xmlFile:getFloat(base .. "#z", 0),
            mode = xmlFile:getInt(base .. "#mode", SPS_DOSE_SRC_WATER), index = xmlFile:getInt(base .. "#ibc"),
            chemical = xmlFile:getString(base .. "#chemical"),
        })
        i = i + 1
    end
end

-- from doseSetupVehicle (the entry is not in the registered list yet: set the selection straight on it)
function SlurryPipeManager:_doseApplyPendingSource(entry)
    local list = self._pendingDoseSources
    if list == nil or #list == 0 then return end
    local x, y, z = doseSavePos(entry)
    if x == nil then return end
    for _, p in ipairs(list) do
        if not p.applied and MathUtil.vector3Length(x - p.x, y - p.y, z - p.z) <= 0.1 then
            p.applied = true
            local base = p.chemical ~= nil and g_fillTypeManager:getFillTypeIndexByName(p.chemical) or nil
            local mode = (p.mode == SPS_DOSE_SRC_IBC or p.mode == SPS_DOSE_SRC_AUTO) and p.mode or SPS_DOSE_SRC_WATER
            entry.dosing.source = { mode = mode, index = mode == SPS_DOSE_SRC_IBC and (p.index or 1) or nil, base = mode == SPS_DOSE_SRC_AUTO and base or nil }
            return
        end
    end
end

-- ---------------------------------------------------------------------------
-- The dose (server, from tickSprayerFlow while a sprayer loads through the OUT fitting cL).
-- Returns "none" (source = Water: the caller carries on with plain water), "done" or "stop", reason.
-- ---------------------------------------------------------------------------
function SlurryPipeManager:doseTickOut(session, cL, dt)
    local bowser = cL.object
    local entry  = self:getLiquidLaneVehicleEntry(bowser)
    if entry == nil or entry.dosing == nil then return "none" end
    local src = entry.dosing.source
    if src.mode == SPS_DOSE_SRC_WATER then return "none" end

    -- the IBCs this selection draws from; one that cannot deliver stops the fill (never a silent fall back to water)
    local ibcs = self:_doseLinkedIbcs(entry)
    local neat = src.mode == SPS_DOSE_SRC_IBC
    local links, base = {}, nil
    if neat then
        for _, l in ipairs(ibcs) do if l.c.doseIndex == src.index then links[1] = l; base = l.base break end end
        if links[1] == nil then
            doseWarn(bowser, "warning_spsDoseIbcMissing")
            return "stop", "selected-ibc-not-connected-or-empty"
        end
        if not links[1].c.ballValveOpen then
            doseWarn(bowser, "warning_spsDoseIbcValve")
            return "stop", "ibc-valve-closed"
        end
    else
        base = autoBase(src, ibcs)
        if base == nil then
            doseWarn(bowser, "warning_spsDoseIbcMissing")
            return "stop", "no-ibc-connected-or-all-empty"
        end
        for _, l in ipairs(ibcs) do
            if l.base == base and l.c.ballValveOpen then links[#links + 1] = l end
        end
        if #links == 0 then
            doseWarn(bowser, "warning_spsDoseIbcValve")
            return "stop", "ibc-valve-closed"
        end
    end

    local sprayer, sFui = session.vehicle, session.vehicleFillUnit or 1
    if sprayer.getFillUnitAllowsFillType ~= nil and not sprayer:getFillUnitAllowsFillType(sFui, base) then
        doseWarn(bowser, "warning_spsChemWashout")
        return "stop", "sprayer-rejects-" .. ftName(base)
    end
    local free = (sprayer:getFillUnitCapacity(sFui) or 0) - (sprayer:getFillUnitFillLevel(sFui) or 0)
    if session.fillTargetRoom ~= nil then free = math.min(free, session.fillTargetRoom) end   -- [SPS 1.0.2.1] "Fill to" amount (SPSM_FillTarget)
    if free <= 0.001 then return "stop", "dest-full" end

    -- [SPS 1.0.2.1] William 2026-11-18 (game test 3: a 2000 l IBC went into the sprayer with 62 l of water - its books
    -- said "ready mix"): an IBC on this bowser IS the concentrate, whatever fill type or books it carries, Chem Mixing on
    -- or off. Every litre to the sprayer = 1 part IBC + N parts tank water (N = the "Chem mix ratio" setting); with Chem
    -- Mixing on the sprayer books it as an on-ratio mix (strength 100 %).
    local mixOn  = SPSChemMix ~= nil and SPSChemMix.isOn ~= nil and SPSChemMix.isOn()
    local parts  = (SPSChemMix ~= nil and SPSChemMix.waterParts ~= nil and SPSChemMix.waterParts()) or 9
    local target = 1 / (parts + 1)
    local sumLevel = 0
    for _, l in ipairs(links) do sumLevel = sumLevel + l.level end
    local ibcShare = 1
    local f = target                       -- part of every delivered litre that comes out of the IBCs
    -- [SPS 1.0.2.1] "IBC n" selected (William 2026-12-07): that IBC alone, as it is - no tank water, and the sprayer books
    -- it at the IBC's OWN strength (concentrate = 1, a booked mix = its share, unbooked = ready mix)
    local neatShare = nil
    if neat then
        f = 1
        if mixOn and SPSChemMix.shareOfVehicle ~= nil then
            neatShare = SPSChemMix.shareOfVehicle(links[1].ibc, links[1].fui, links[1].ft)
        end
    end

    local amount = math.min((session.baseLitersPerSecond or 200) * dt * 0.001, free, sumLevel / f)
    local tFui = cL.fillUnitIndex or 1
    if f < 0.999 then
        local tLvl = bowser:getFillUnitFillLevel(tFui) or 0
        local tFt  = bowser:getFillUnitFillType(tFui)
        if tLvl <= 0.001 or tFt ~= FillType.WATER then
            doseWarn(bowser, "warning_spsDoseNoWater")
            return "stop", "no-water-in-bowser"
        end
        amount = math.min(amount, tLvl / (1 - f))
    end
    if amount <= 0.0001 then return "stop", "zero-amount" end

    -- into the sprayer as ONE deposit of the ready mix, the concentrate share riding along for its books
    local before = sprayer:getFillUnitFillLevel(sFui) or 0
    if neat then
        if neatShare ~= nil then SPSChemMix.ctx = { share = neatShare } end
    elseif mixOn then
        SPSChemMix.ctx = { share = f * ibcShare }
    end
    self:addToSource({ type = "FILL_UNIT_ONLY", vehicle = sprayer, fillUnitIndex = sFui }, amount, base, sprayer)
    if SPSChemMix ~= nil then SPSChemMix.ctx = nil end
    local applied = (sprayer:getFillUnitFillLevel(sFui) or 0) - before
    if applied <= 0.0001 then return "stop", "sprayer-took-nothing" end

    -- out of the IBCs: the same litres from each, a dry one's part goes to the others
    local fromIbc   = applied * f
    local fromWater = applied - fromIbc
    local remaining, active = fromIbc, links
    while remaining > 0.0001 and #active > 0 do
        local per, nextActive = remaining / #active, {}
        for _, l in ipairs(active) do
            local take = math.min(per, l.level)
            if take > 0 then
                self:removeFromSource(l.src, take, l.ft, bowser)
                l.level   = l.level - take
                remaining = remaining - take
            end
            if l.level > 0.0001 then nextActive[#nextActive + 1] = l end
        end
        if #nextActive == #active and per <= 0.0001 then break end
        active = nextActive
    end
    if fromWater > 0.0001 then
        self:removeFromSource({ type = "FILL_UNIT_ONLY", vehicle = bowser, fillUnitIndex = tFui }, fromWater, FillType.WATER, bowser)
    end
    if session._doseLogMs == nil or (g_time or 0) - session._doseLogMs >= 1000 then
        session._doseLogMs = g_time or 0
        doseLog("%s -> %s: %.2f l of %s (IBC %.2f from %d, water %.2f, conc share %.3f)", cfgName(bowser), cfgName(sprayer),
            applied, ftName(base), fromIbc, #links, fromWater, f * ibcShare)
    end
    return "done"
end

-- ---------------------------------------------------------------------------
-- Display: one line per IBC connected by pipe (control node), and the fitting's name for its valve prompt
-- ---------------------------------------------------------------------------
function SlurryPipeManager:doseInfoLines(vehicle)
    local entry = self:getLiquidLaneVehicleEntry(vehicle)
    if entry == nil or entry.dosing == nil then return nil end
    local lines = {}
    for _, c in ipairs(entry.couplings) do
        if c.doseRole == SPS_DOSE_ROLE_CHEM then
            local link = self:_doseValidLink(c)
            if link ~= nil then
                local ft, lvl = ibcContent(link)
                local title = g_i18n:getText("sps_doseEmpty")
                if ft ~= nil then title = ftTitle(ft) end
                lines[#lines + 1] = string.format(g_i18n:getText("sps_doseIbcLine"), c.doseIndex or 0, title, math.floor(lvl + 0.5),
                    g_i18n:getText(c.ballValveOpen and "sps_doseValveOpen" or "sps_doseValveClosed"))
            end
        end
    end
    return lines
end

function SlurryPipeManager:doseFittingLabel(c)
    if c == nil or c.doseRole == nil then return nil end
    if c.doseRole == SPS_DOSE_ROLE_CHEM then return string.format(g_i18n:getText("sps_doseFittingIbc"), c.doseIndex or 0) end
    if c.doseRole == SPS_DOSE_ROLE_WATER then return g_i18n:getText("sps_doseFittingWater") end
    return g_i18n:getText("sps_doseFittingOut")
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.1] FLOW DOOR (William 2026-11-18, Bailey Bowser rear doors): <flowDoor openTime="1"/> on a vehicle
-- <liquidPipeSystem>. The door IS the vehicle's own Foldable (the mod's XML is not ours to edit): N at the control node
-- runs the vehicle's fold (Foldable:setFoldDirection - its own event, its own savegame state), and nothing flows through
-- the WATER / OUT fittings unless the fold animation stands at openTime (0 or 1). Pipes may stay plugged with it shut.
-- ---------------------------------------------------------------------------
function SlurryPipeManager:doseReadFlowDoor(xmlFile, kp, vehicle, entry)
    if not xmlFile:hasProperty(kp .. "flowDoor") then return end
    local spec = vehicle.spec_foldable
    if spec == nil or not spec.hasFoldingParts or vehicle.setFoldDirection == nil then
        print(string.format("%s WARNING: <flowDoor> on %s but the vehicle has no fold animation - ignored", SPS_DOSE_TAG, cfgName(vehicle)))
        return
    end
    entry.flowDoor = {
        openTime  = (xmlFile:getFloat(kp .. "flowDoor#openTime", 1) >= 0.5) and 1 or 0,
        textOpen  = xmlFile:getString(kp .. "flowDoor#textOpen"),
        textClose = xmlFile:getString(kp .. "flowDoor#textClose"),
    }
    spsInfo(string.format("%s %s: flow door = its fold animation, open at time %d", SPS_DOSE_TAG, cfgName(vehicle), entry.flowDoor.openTime))
end

-- fully open (or no door at all)
function SlurryPipeManager:llFlowDoorOpen(vehicle)
    local entry = vehicle ~= nil and self.getLiquidLaneVehicleEntry ~= nil and self:getLiquidLaneVehicleEntry(vehicle) or nil
    local door = entry ~= nil and entry.flowDoor or nil
    if door == nil then return true end
    local spec = vehicle.spec_foldable
    if spec == nil then return true end
    return math.abs((spec.foldAnimTime or 0) - door.openTime) < 0.01
end

-- open or on its way open (the prompt then offers "close")
function SlurryPipeManager:llFlowDoorOpening(vehicle)
    local entry = self:getLiquidLaneVehicleEntry(vehicle)
    local door = entry ~= nil and entry.flowDoor or nil
    local spec = vehicle.spec_foldable
    if door == nil or spec == nil then return false end
    local openDir = door.openTime == 1 and 1 or -1
    if (spec.foldMoveDirection or 0) ~= 0 then return spec.foldMoveDirection == openDir end
    return math.abs((spec.foldAnimTime or 0) - door.openTime) < 0.5
end

function SlurryPipeManager:llFlowDoorToggle(vehicle)
    local entry = self:getLiquidLaneVehicleEntry(vehicle)
    local door = entry ~= nil and entry.flowDoor or nil
    if door == nil or vehicle.setFoldDirection == nil then return false end
    local openDir = door.openTime == 1 and 1 or -1
    vehicle:setFoldDirection(self:llFlowDoorOpening(vehicle) and -openDir or openDir)
    return true
end

-- false + a throttled warning when the door of this dosing / lane vehicle is not open
function SlurryPipeManager:llFlowDoorGate(vehicle)
    if self:llFlowDoorOpen(vehicle) then return true end
    doseWarn(vehicle, "warning_spsDoseDoorClosed")
    return false
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.1] <liquidPipeSystem disableFillTrigger="true">: the vehicle's vanilla FillTriggerVehicle (the "R = refill"
-- another machine gets when it stands in the bowser's trigger) is switched off - on this bowser liquid only leaves by pipe.
-- The trigger object stays (the specialization's stream / delete code expects it); it just never offers itself again.
-- ---------------------------------------------------------------------------
function SlurryPipeManager:doseDisableFillTrigger(vehicle)
    -- [SPS 1.0.2.1] ...and the WaterTrailer specialization's own "Refill <type>" (F1 menu, William's test 2026-11-18 14:18:
    -- "refill mobile water tanker"): WaterTrailer.onUpdateTick adds spec.activatable whenever the fill node is near water
    -- (WaterTrailer.lua:57-63) - the instance now always answers "not activatable", and a running refill is stopped.
    if vehicle ~= nil then vehicle._spsNoVanillaRefill = true end   -- read by the FillTrigger hook in init.lua: no IBC / pallet "R = refill" into it
    local wt = vehicle ~= nil and vehicle.spec_waterTrailer or nil
    if wt ~= nil and wt.activatable ~= nil and not wt.activatable._spsDisabled then
        wt.activatable._spsDisabled = true
        wt.activatable.getIsActivatable = function() return false end
        if g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
            g_currentMission.activatableObjectsSystem:removeActivatable(wt.activatable)
        end
        if vehicle.isServer and wt.isFilling and vehicle.setIsWaterTrailerFilling ~= nil then vehicle:setIsWaterTrailerFilling(false) end
        spsInfo(string.format("%s %s: vanilla water-trailer refill switched off", SPS_DOSE_TAG, cfgName(vehicle)))
    end
    local spec = vehicle ~= nil and vehicle.spec_fillTriggerVehicle or nil
    local ft = spec ~= nil and spec.fillTrigger or nil
    if ft == nil or ft._spsDisabled then return end
    ft._spsDisabled = true
    ft.isEnabled = false                                   -- FillTrigger.fillTriggerCallback: no new vehicles
    for v in pairs(ft.vehiclesTriggerCount or {}) do       -- anything already standing in it
        if v ~= nil and v.removeFillUnitTrigger ~= nil then v:removeFillUnitTrigger(ft) end
    end
    ft.vehiclesTriggerCount, ft.vehicleToFillUnitIndices = {}, {}
    ft.getIsActivatable = function() return false end
    spsInfo(string.format("%s %s: vanilla refill trigger switched off", SPS_DOSE_TAG, cfgName(vehicle)))
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.1] ORIGINAL pipe mode (William 2026-12-07: "write the connect pipe from bowser when in orig mode").
-- The fitting prompts are SPSLaneValveActivatable (one per fitting): R = connect / disconnect THAT fitting.
--   CHEM   the nearest free IBC coupler within the 80 mm reach of the fitting (llConnectReach, mount to mount - no arc
--          test: the IBC rides on the deck beside its fitting). Hose on = dose link + line valve open; hose off = both gone.
--   WATER / OUT  the normal lane connect for that fitting (onLiquidLaneConnect); findOverlappingLiquidLaneCoupler filters
--          by role (OUT = sprayer vehicles only, WATER = water sources / tankers, never an IBC).
-- ---------------------------------------------------------------------------
function SlurryPipeManager:doseFindIbcInReach(cL)
    if cL == nil or cL.doseRole ~= SPS_DOSE_ROLE_CHEM or cL.doseLink ~= nil then return nil end
    local best, bestGap = nil, math.huge
    for _, pEntry in ipairs(self.registeredSprayerPlaceables or {}) do
        for _, sc in ipairs(pEntry.isSourceVehicle and pEntry.couplings or {}) do
            if isIbcCoupling(sc) and not sc.isConnected and sc.physPipe == nil and sc.doseLinkOf == nil then
                local gap = self:llCouplingGap(cL, sc)
                if gap <= self:llConnectReach(cL, sc) and gap < bestGap then best, bestGap = sc, gap end
            end
        end
    end
    return best
end

-- every peer. ibc == nil = take the hose off.
function SlurryPipeManager:applyDoseOrigLink(bowser, couplingId, ibc, ibcCouplingId)
    local cL = self:_findLiquidLaneCouplingById(bowser, couplingId)
    if cL == nil or cL.doseRole ~= SPS_DOSE_ROLE_CHEM then return false end
    if ibc == nil then
        if cL.doseLink == nil then return false end
        self:_doseBreakLink(cL, "hose taken off")
        self:applyLaneFittingValve(cL, false)
        return true
    end
    local cS = self:_findSprayerCouplingById(ibc, ibcCouplingId, true)
    if cS == nil or not isIbcCoupling(cS) then return false end
    if cL.doseLink ~= nil then
        if cL.doseLink.coupling == cS then return true end
        self:_doseBreakLink(cL, "hose moved to another IBC")
    end
    if cS.doseLinkOf ~= nil or cS.isConnected or cS.physPipe ~= nil then return false end
    self:_doseMakeLink(cL, cS, true)
    self:applyLaneFittingValve(cL, true)
    return true
end

-- R at a CHEM fitting (local player)
function SlurryPipeManager:onDoseOrigToggle(cL)
    if cL == nil or cL.object == nil or self.physicalPipesEnabled == true then return end
    if cL.doseLink ~= nil then
        SPSDoseLinkEvent.sendEvent(cL.object, cL.id, nil, 0)
        return
    end
    local cS = self:doseFindIbcInReach(cL)
    if cS ~= nil then SPSDoseLinkEvent.sendEvent(cL.object, cL.id, cS.sourceEntry.vehicle, cS.id) end
end

-- server: a request is checked again here (reach, free IBC), then applied and sent to everybody
function SlurryPipeManager:doseOrigLinkRequest(bowser, couplingId, ibc, ibcCouplingId)
    if g_server == nil or self.physicalPipesEnabled == true then return false end
    if ibc ~= nil then
        local cL = self:_findLiquidLaneCouplingById(bowser, couplingId)
        local cS = self:_findSprayerCouplingById(ibc, ibcCouplingId, true)
        if cL == nil or cS == nil or self:llCouplingGap(cL, cS) > self:llDropReach(cL, cS) then
            print(string.format("%s IBC hose refused: fitting or IBC not found, or out of reach", SPS_DOSE_TAG))
            return false
        end
    end
    if not self:applyDoseOrigLink(bowser, couplingId, ibc, ibcCouplingId) then return false end
    g_server:broadcastEvent(SPSDoseLinkEvent.new(bowser, couplingId, ibc, ibcCouplingId), nil, nil, bowser, nil, nil, true)
    return true
end

-- every frame, from updateLiquidLanes: the hoses follow their ends; server: a hose pulled past its reach comes off,
-- saved hoses are put back once both ends exist, switching to PHYSICAL takes them all off (doseRemoveOrigLinks)
function SlurryPipeManager:doseUpdate(dt)
    local vis = g_spsLiquidLanePipeVisual
    for _, entry in ipairs(self.registeredLiquidLaneVehicles or {}) do
        for _, c in ipairs(entry.dosing ~= nil and entry.couplings or {}) do
            local link = c.doseLink
            if link ~= nil and link.orig then
                local cS = link.coupling
                local ok = cS ~= nil and cS.mountNode ~= nil and entityExists(cS.mountNode) and c.mountNode ~= nil and entityExists(c.mountNode)
                if ok and link.pipeInst ~= nil and vis ~= nil then vis:updatePipe(link.pipeInst) end
                if g_server ~= nil and (not ok or self:llCouplingGap(c, cS) > self:llDropReach(c, cS)) then
                    if self:applyDoseOrigLink(entry.object, c.id, nil, 0) then
                        g_server:broadcastEvent(SPSDoseLinkEvent.new(entry.object, c.id, nil, 0), nil, nil, entry.object, nil, nil, true)
                    end
                end
            end
        end
    end
    local list = self._pendingDoseLinks
    if g_server ~= nil and list ~= nil and #list > 0 then
        self._pendingDoseLinksMs = (self._pendingDoseLinksMs or 0) + dt
        local kept = {}
        for _, p in ipairs(list) do
            local cL, bowser = self:_findLiquidLaneCouplingAtPos(p.ax, p.ay, p.az, true)
            local cS, ibc = self:_findSprayerCouplingAtPos(p.bx, p.by, p.bz)
            if cL ~= nil and cS ~= nil and self.physicalPipesEnabled ~= true then
                self:doseOrigLinkRequest(bowser, cL.id, ibc, cS.id)
            elseif self._pendingDoseLinksMs < 15000 then
                kept[#kept + 1] = p
            else
                print(string.format("%s saved IBC hose not restored: %s", SPS_DOSE_TAG, cL == nil and "bowser fitting not found" or "IBC not found"))
            end
        end
        self._pendingDoseLinks = kept
    end
end

function SlurryPipeManager:doseRemoveOrigLinks()
    if g_server == nil then return 0 end
    local n = 0
    for _, entry in ipairs(self.registeredLiquidLaneVehicles or {}) do
        for _, c in ipairs(entry.dosing ~= nil and entry.couplings or {}) do
            if c.doseLink ~= nil and c.doseLink.orig and self:applyDoseOrigLink(entry.object, c.id, nil, 0) then
                g_server:broadcastEvent(SPSDoseLinkEvent.new(entry.object, c.id, nil, 0), nil, nil, entry.object, nil, nil, true)
                n = n + 1
            end
        end
    end
    return n
end

SPSDoseLinkEvent = {}
SPSDoseLinkEvent_mt = Class(SPSDoseLinkEvent, Event)
InitEventClass(SPSDoseLinkEvent, "SPSDoseLinkEvent")

function SPSDoseLinkEvent.emptyNew()
    return Event.new(SPSDoseLinkEvent_mt)
end

function SPSDoseLinkEvent.new(object, couplingId, ibc, ibcCouplingId)
    local self = SPSDoseLinkEvent.emptyNew()
    self.object, self.couplingId, self.ibc, self.ibcCouplingId = object, couplingId or 0, ibc, ibcCouplingId or 0
    return self
end

function SPSDoseLinkEvent:readStream(streamId, connection)
    self.object     = NetworkUtil.readNodeObject(streamId)
    self.couplingId = streamReadInt32(streamId)
    if streamReadBool(streamId) then
        self.ibc           = NetworkUtil.readNodeObject(streamId)
        self.ibcCouplingId = streamReadInt32(streamId)
    else
        self.ibc, self.ibcCouplingId = nil, 0
    end
    self:run(connection)
end

function SPSDoseLinkEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.object)
    streamWriteInt32(streamId, self.couplingId or 0)
    if streamWriteBool(streamId, self.ibc ~= nil) then
        NetworkUtil.writeNodeObject(streamId, self.ibc)
        streamWriteInt32(streamId, self.ibcCouplingId or 0)
    end
end

function SPSDoseLinkEvent:run(connection)
    if g_slurryPipeManager == nil then return end
    if not connection:getIsServer() then
        g_slurryPipeManager:doseOrigLinkRequest(self.object, self.couplingId, self.ibc, self.ibcCouplingId)   -- a client's request
    else
        g_slurryPipeManager:applyDoseOrigLink(self.object, self.couplingId, self.ibc, self.ibcCouplingId)
    end
end

function SPSDoseLinkEvent.sendEvent(object, couplingId, ibc, ibcCouplingId)
    if g_server ~= nil then
        g_slurryPipeManager:doseOrigLinkRequest(object, couplingId, ibc, ibcCouplingId)
    else
        g_client:getServerConnection():sendEvent(SPSDoseLinkEvent.new(object, couplingId, ibc, ibcCouplingId))
    end
end
