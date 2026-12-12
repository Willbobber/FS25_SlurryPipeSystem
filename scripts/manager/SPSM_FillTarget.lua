-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
-- Version: 1.0.2.1

-- SPSM_FillTarget.lua
-- [SPS 1.0.2.1] "Fill to" amount (player request 2026-12-07: "enter the exact amount you want to pump in"; William's
-- decisions: FILL TO a level, reset after each fill, both typed and set amounts, the same on the silo's Fill IBC).
--   * Sprayer (SPSSprayerPumpControl): while loading, the flow stops by itself when the sprayer's tank reaches the
--     target level. Applies to everything the sprayer loads through a pipe (IBC, silo, tanker, dosing bowser).
--   * Silo "Fill <IBC>" (SPSM_SiloFill): the same for the IBC on the silo's coupler.
-- Two keys at the control: SPS_FILL_TARGET steps through the set amounts, SPS_FILL_TARGET_TYPE opens the game's text
-- box (TextInputDialog.show, TextInputDialog.lua:9) for an exact number. nil target = Full (the default).
-- The target is cleared whenever that flow stops (reached, B, or anything else): a forgotten amount never short-fills
-- the next load. Server holds the value; SPSFillTargetEvent carries it (coupler id 0 = a sprayer vehicle).

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSM_FillTarget 1.0.2.1 loaded") end

SlurryPipeManager.FILL_TARGET_PRESETS = { 100, 250, 500, 750, 1000, 1500, 2000, 3000, 5000, 7500, 10000, 15000, 20000 }
SlurryPipeManager.FILL_TARGET_MAX     = 1000000   -- sanity cap for a typed number (20 bits on the wire)

-- [SPS 2026-12-12] CHEMICAL DOSE (William: "if i add chem from a tub and i only want to add x amount"): the same two
-- keys and the same event, coupler id 255. It is an AMOUNT of concentrate poured into the chem bowl by hand, not a
-- tank level: state.chemDose = the amount asked for (every machine, for the prompt), state.chemDoseLeft = what may
-- still go in (server; SPSChemMix.addFillLevel takes it down and refuses the rest). Cleared when the bowl's cover is
-- shut (SPSChemStation.update) or a new amount is set.
SlurryPipeManager.FILL_TARGET_CHEM   = 255
-- [SPS 2026-12-12] WATER DOSE, coupler id 254 (mix calculator, SPSMixDialog): litres of water the sprayer's chem tank
-- still takes - by pipe (fillTargetRoom below stops the flow) or any other way (SPSChemMix water wrapper refuses the
-- rest). state.waterDose / state.waterDoseLeft, same pattern as the chemical dose.
SlurryPipeManager.FILL_TARGET_WATER  = 254
SlurryPipeManager.DOSE_FIELDS = { [255] = { "chemDose", "chemDoseLeft" }, [254] = { "waterDose", "waterDoseLeft" } }
SlurryPipeManager.DOSE_CLEAR_MS = 5000   -- a reached dose is cleared this long after the last litre was refused
SlurryPipeManager.CHEM_DOSE_PRESETS  = { 1, 2, 5, 10, 15, 20, 25, 50, 100 }

-- the tank a target is about: returns vehicle, fillUnitIndex
function SlurryPipeManager:fillTargetTank(object, couplingId)
    if couplingId == nil or couplingId == 0 or SlurryPipeManager.DOSE_FIELDS[couplingId] ~= nil then
        local entry = self:getSprayerVehicleEntry(object)
        if entry == nil then return nil end
        return object, (entry.couplings[1] ~= nil and entry.couplings[1].fillUnitIndex) or 1
    end
    local _, sc = self:siloFillFindCoupling(object, couplingId)
    local ibcEntry = sc ~= nil and self:siloFillIbcEntry(sc) or nil
    if ibcEntry == nil then return nil end
    return ibcEntry.object, (ibcEntry.sourceEntry ~= nil and ibcEntry.sourceEntry.fillUnitIndex) or 1
end

function SlurryPipeManager:getFillTarget(object, couplingId)
    local doseF = SlurryPipeManager.DOSE_FIELDS[couplingId or 0]
    if doseF ~= nil then
        local entry = self:getSprayerVehicleEntry(object)
        return entry ~= nil and entry.state[doseF[1]] or nil
    end
    if couplingId == nil or couplingId == 0 then
        local entry = self:getSprayerVehicleEntry(object)
        return entry ~= nil and entry.state.fillTarget or nil
    end
    local _, sc = self:siloFillFindCoupling(object, couplingId)
    return sc ~= nil and sc.fillTarget or nil
end

-- every machine: store the value (nil / 0 = Full)
function SlurryPipeManager:applyFillTarget(object, couplingId, litres)
    if litres ~= nil and litres <= 0 then litres = nil end
    local doseF = SlurryPipeManager.DOSE_FIELDS[couplingId or 0]
    if doseF ~= nil then
        local entry = self:getSprayerVehicleEntry(object)
        if entry ~= nil then
            entry.state[doseF[1]], entry.state[doseF[2]] = litres, litres
            entry.state[doseF[1] .. "DoneTime"] = nil
        end
        return
    end
    if couplingId == nil or couplingId == 0 then
        local entry = self:getSprayerVehicleEntry(object)
        if entry ~= nil then entry.state.fillTarget = litres end
    else
        local _, sc = self:siloFillFindCoupling(object, couplingId)
        if sc ~= nil then sc.fillTarget = litres end
    end
end

-- server: set + tell everyone
function SlurryPipeManager:setFillTargetServer(object, couplingId, litres)
    if g_server == nil or object == nil then return end
    if SlurryPipeManager.DOSE_FIELDS[couplingId or 0] ~= nil then
        -- a dose: whole litres, 0 / nil = no limit. Setting the same amount again starts it afresh.
        if litres ~= nil then litres = math.floor(litres + 0.5) end
        if litres ~= nil and litres <= 0 then litres = nil end
        self:applyFillTarget(object, couplingId, litres)
        g_server:broadcastEvent(SPSFillTargetEvent.new(object, couplingId, litres))
        return
    end
    if litres ~= nil then
        litres = math.floor(litres + 0.5)
        local v, fui = self:fillTargetTank(object, couplingId)
        local cap = v ~= nil and v:getFillUnitCapacity(fui) or nil
        -- at or above the tank's size is simply Full; at or below what is in it already is no target at all
        if litres <= 0 or (cap ~= nil and litres >= cap) then litres = nil end
        if litres ~= nil and v ~= nil and litres <= (v:getFillUnitFillLevel(fui) or 0) + 0.5 then litres = nil end
    end
    if self:getFillTarget(object, couplingId) == litres then return end
    self:applyFillTarget(object, couplingId, litres)
    g_server:broadcastEvent(SPSFillTargetEvent.new(object, couplingId, litres))
end

-- any machine: ask for a target
function SlurryPipeManager:requestFillTarget(object, couplingId, litres)
    if g_server ~= nil then
        self:setFillTargetServer(object, couplingId, litres)
    else
        g_client:getServerConnection():sendEvent(SPSFillTargetEvent.new(object, couplingId, litres))
    end
end

-- the next set amount above what is in the tank now; after the last one comes Full (nil)
function SlurryPipeManager:fillTargetNextPreset(object, couplingId)
    if couplingId == SlurryPipeManager.FILL_TARGET_CHEM then
        local cur = self:getFillTarget(object, couplingId)
        for _, p in ipairs(SlurryPipeManager.CHEM_DOSE_PRESETS) do
            if cur == nil or p > cur then return p end
        end
        return nil
    end
    local v, fui = self:fillTargetTank(object, couplingId)
    if v == nil then return nil end
    local cap, level = v:getFillUnitCapacity(fui) or 0, v:getFillUnitFillLevel(fui) or 0
    local cur = self:getFillTarget(object, couplingId)
    for _, p in ipairs(SlurryPipeManager.FILL_TARGET_PRESETS) do
        if p > level + 0.5 and p < cap and (cur == nil or p > cur) then return p end
    end
    return nil
end

-- prompt text "Fill to: Full" / "Fill to: 500 l"
function SlurryPipeManager:fillTargetText(object, couplingId)
    local t = self:getFillTarget(object, couplingId)
    if couplingId == SlurryPipeManager.FILL_TARGET_CHEM then
        local function tx(key, fallback) return g_i18n:hasText(key) and g_i18n:getText(key) or fallback end
        local amount = t == nil and tx("sps_chemDoseNoLimit", "No limit") or string.format("%d l", t)
        return string.format(tx("action_spsChemDose", "Chemical to add: %s"), amount)
    end
    local amount
    if t == nil then
        amount = g_i18n:getText("sps_fillTargetFull")
    elseif g_i18n.formatVolume ~= nil then
        amount = g_i18n:formatVolume(t, 0)
    else
        amount = string.format("%d l", t)
    end
    return string.format(g_i18n:getText("action_spsFillTarget"), amount)
end

-- the typed amount: the game's text box, digits only make sense; empty / 0 / nonsense = Full
function SlurryPipeManager:fillTargetAskAmount(object, couplingId)
    if TextInputDialog == nil or TextInputDialog.show == nil then return end
    local cur = self:getFillTarget(object, couplingId)
    if couplingId == SlurryPipeManager.FILL_TARGET_CHEM then
        local prompt = g_i18n:hasText("sps_chemDoseAsk") and g_i18n:getText("sps_chemDoseAsk") or "Litres of chemical to add (0 = no limit)"
        TextInputDialog.show(function(text, clickOk)
            if not clickOk then return end
            local n = tonumber((tostring(text or ""):gsub("[^%d%.]", "")))
            if n ~= nil and n > SlurryPipeManager.FILL_TARGET_MAX then n = SlurryPipeManager.FILL_TARGET_MAX end
            g_slurryPipeManager:requestFillTarget(object, couplingId, n)
        end, nil, cur ~= nil and tostring(cur) or "", prompt, prompt, 7)
        return
    end
    local v, fui = self:fillTargetTank(object, couplingId)
    local cap = v ~= nil and v:getFillUnitCapacity(fui) or 0
    local prompt = string.format(g_i18n:getText("sps_fillTargetAsk"), math.floor(cap + 0.5))
    -- TextInputDialog.show(callback, target, defaultText, dialogPrompt, imePrompt, maxCharacters, confirmText): target nil
    -- -> callback(text, clickOk)
    TextInputDialog.show(function(text, clickOk)
        if not clickOk then return end
        local n = tonumber((tostring(text or ""):gsub("[^%d%.]", "")))
        if n ~= nil and n > SlurryPipeManager.FILL_TARGET_MAX then n = SlurryPipeManager.FILL_TARGET_MAX end
        -- already at or above that level: say so, nothing is set
        local tv, tf = g_slurryPipeManager:fillTargetTank(object, couplingId)
        if n ~= nil and n > 0 and tv ~= nil and n <= (tv:getFillUnitFillLevel(tf) or 0) + 0.5 then
            g_currentMission:showBlinkingWarning(string.format(g_i18n:getText("sps_fillTargetAlready"), math.floor((tv:getFillUnitFillLevel(tf) or 0) + 0.5)), 3500)
            return
        end
        g_slurryPipeManager:requestFillTarget(object, couplingId, n)
    end, nil, cur ~= nil and tostring(cur) or "", prompt, prompt, 7)
end

-- ---------------------------------------------------------------------------
-- Sprayer side (server), called from tickSprayerFlow while loading.
-- returns room (litres still wanted) or nil = no target; room <= 0 = reached (the flow has been stopped)
-- ---------------------------------------------------------------------------
function SlurryPipeManager:fillTargetRoom(vehicle, state, fillUnitIndex)
    if state == nil then return nil end
    -- [SPS 2026-12-12] water dose (mix calculator): limits a pipe load into the chem tank the same way
    local doseRoom = nil
    if state.waterDoseLeft ~= nil then
        local _, chemFui = self:fillTargetTank(vehicle, SlurryPipeManager.FILL_TARGET_WATER)
        if chemFui == fillUnitIndex then doseRoom = state.waterDoseLeft end
    end
    if state.fillTarget == nil and doseRoom == nil then return nil end
    local room = math.huge
    if state.fillTarget ~= nil then room = state.fillTarget - (vehicle:getFillUnitFillLevel(fillUnitIndex) or 0) end
    if doseRoom ~= nil then room = math.min(room, doseRoom) end
    if room > 0.01 then return room end
    print(string.format("[SPS FILL] %s reached: %s - flow stopped",
        (doseRoom ~= nil and doseRoom <= 0.01) and string.format("water amount %d l", state.waterDose or 0)
            or string.format("target %d l", state.fillTarget or 0), tostring(vehicle.configFileName)))
    if state.valveOpen then self:onSprayerToggleValve(vehicle) end   -- the same stop as B (clears the target, hook below)
    self:setFillTargetServer(vehicle, 0, nil)
    if doseRoom ~= nil and doseRoom <= 0.01 then self:setFillTargetServer(vehicle, SlurryPipeManager.FILL_TARGET_WATER, nil) end
    return 0
end

-- [SPS 2026-12-12] server, every frame (SPSChemStation.update): a dose that has been reached is cleared once nothing has
-- been refused for DOSE_CLEAR_MS (the container stopped pouring), so the next mix starts without a stale limit
function SlurryPipeManager:tickDoses(entry)
    local state = entry.state
    if state == nil or g_server == nil then return end
    for id, f in pairs(SlurryPipeManager.DOSE_FIELDS) do
        local left = state[f[2]]
        if left ~= nil and left <= 0.0005 then
            local key = f[1] .. "DoneTime"
            state[key] = state[key] or (g_time or 0)
            if (g_time or 0) - state[key] > SlurryPipeManager.DOSE_CLEAR_MS then
                self:setFillTargetServer(entry.object, id, nil)
            end
        end
    end
end

-- reset after each fill: whenever the sprayer's flow goes OFF, by B or by anything else
if not SlurryPipeManager._fillTargetHooked then
    SlurryPipeManager._fillTargetHooked = true
    local origToggle = SlurryPipeManager.onSprayerToggleValve
    SlurryPipeManager.onSprayerToggleValve = function(self, object)
        origToggle(self, object)
        if g_server ~= nil then
            local entry = self:getSprayerVehicleEntry(object)
            if entry ~= nil and not entry.state.valveOpen and entry.state.fillTarget ~= nil then
                self:setFillTargetServer(object, 0, nil)
            end
        end
    end
end

-- ...and the same when a CLIENT stopped the flow: that arrives on the server as SPSSprayerValveStateEvent, which sets
-- the state itself (SPSSprayerEvents.lua) and never goes through onSprayerToggleValve
if SPSSprayerValveStateEvent ~= nil and not SPSSprayerValveStateEvent._fillTargetHooked then
    SPSSprayerValveStateEvent._fillTargetHooked = true
    local origRun = SPSSprayerValveStateEvent.run
    SPSSprayerValveStateEvent.run = function(self, connection)
        origRun(self, connection)
        if g_server ~= nil and self.object ~= nil and not self.valveOpen and g_slurryPipeManager ~= nil
        and g_slurryPipeManager:getFillTarget(self.object, 0) ~= nil then
            g_slurryPipeManager:setFillTargetServer(self.object, 0, nil)
        end
    end
end

-- a joining client learns the targets that are set
function SlurryPipeManager:fillTargetSendJoinState(connection)
    for _, e in ipairs(self.registeredSprayerVehicles or {}) do
        if e.state ~= nil and e.state.fillTarget ~= nil and e.object ~= nil then
            connection:sendEvent(SPSFillTargetEvent.new(e.object, 0, e.state.fillTarget))
        end
    end
    for _, e in ipairs(self.registeredSprayerPlaceables or {}) do
        if not e.isSourceVehicle and e.object ~= nil then
            for _, sc in ipairs(e.couplings) do
                if sc.fillTarget ~= nil then connection:sendEvent(SPSFillTargetEvent.new(e.object, sc.id, sc.fillTarget)) end
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Event: client -> server = request; server -> clients = the value
-- ---------------------------------------------------------------------------
SPSFillTargetEvent = {}
SPSFillTargetEvent_mt = Class(SPSFillTargetEvent, Event)
InitEventClass(SPSFillTargetEvent, "SPSFillTargetEvent")

function SPSFillTargetEvent.emptyNew()
    return Event.new(SPSFillTargetEvent_mt)
end

function SPSFillTargetEvent.new(object, couplingId, litres)
    local self = SPSFillTargetEvent.emptyNew()
    self.object, self.couplingId = object, couplingId or 0
    self.litres = math.max(0, math.min(SlurryPipeManager.FILL_TARGET_MAX, math.floor((litres or 0) + 0.5)))
    return self
end

function SPSFillTargetEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.object)
    streamWriteUIntN(streamId, self.couplingId or 0, 8)
    streamWriteUIntN(streamId, self.litres or 0, 20)
end

function SPSFillTargetEvent:readStream(streamId, connection)
    self.object     = NetworkUtil.readNodeObject(streamId)
    self.couplingId = streamReadUIntN(streamId, 8)
    self.litres     = streamReadUIntN(streamId, 20)
    self:run(connection)
end

function SPSFillTargetEvent:run(connection)
    local mgr = g_slurryPipeManager
    if mgr == nil or self.object == nil then return end
    local litres = self.litres ~= nil and self.litres > 0 and self.litres or nil
    if not connection:getIsServer() then
        mgr:setFillTargetServer(self.object, self.couplingId, litres)
    else
        mgr:applyFillTarget(self.object, self.couplingId, litres)
    end
end
