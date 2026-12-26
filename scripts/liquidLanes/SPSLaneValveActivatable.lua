-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
-- Version: 1.0.1.8

-- SPSLaneValveActivatable.lua
-- [SPS 1.0.1.8] Walk-up prompt at a BARN's 80 mm lane fitting (water / milk coupler), PHYSICAL pipe mode only.
-- (The vehicle fitting's valve is R at the vehicle's control node, SPSLiquidLaneControl, since 2026-10-18 -
-- two activatables in one spot hide each other.) William 2026-10-17: water and milk work "the same as slurry" - a valve at
-- every fitting, the tanker is always the pump. R toggles THIS fitting's ball valve (coupling.ballValveOpen;
-- the coupling's valveAnimation is the handle). Liquid moves only while both fittings' valves are open AND
-- the pump runs (B at the tanker's control node, SPSLiquidLaneControl). Server-authoritative through
-- SPSLaneFittingValveEvent. Standard IActivatable contract (activateText + run), like SPSBuyStationActivatable.

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSLaneValveActivatable 1.0.1.8 loaded") end

SPSLaneValveActivatable = {}
SPSLaneValveActivatable.__index = SPSLaneValveActivatable
SPSLaneValveActivatable.RADIUS = 2.0   -- metres from the fitting's inNode

local function anchorNode(c)
    if c == nil then return nil end
    local n = c.inNode or c.mountNode
    if n == nil or n == 0 or not entityExists(n) then return nil end
    return n
end

function SPSLaneValveActivatable.new(coupling)
    local self = setmetatable({}, SPSLaneValveActivatable)
    self.coupling     = coupling
    self.activateText = ""
    return self
end

function SPSLaneValveActivatable:delete()
    if g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        g_currentMission.activatableObjectsSystem:removeActivatable(self)
    end
end

function SPSLaneValveActivatable:getIsActivatable()
    if SPSAccess ~= nil and not SPSAccess.localCanUse(self.coupling) then return false end   -- [SPS 1.0.1.8] farm permission
    if g_localPlayer == nil or g_slurryPipeManager == nil then return false end
    local c = self.coupling
    if c == nil then return false end
    -- [SPS 1.0.2.1] ORIGINAL pipe mode: only a dosing bowser's fittings (SPSM_Dosing) - R connects / disconnects this one
    local orig = g_slurryPipeManager.physicalPipesEnabled ~= true
    if orig and c.doseRole == nil then return false end
    if c.hasValve == false then return false end   -- [SPS 1.0.2.3] 2026-12-26 valve="false": nothing to turn (Rudolf Hormann barns)
    -- [SPS 1.0.2.2 IC] pipe mode + an Interactive Control click point on this fitting's valve: no R prompt
    -- [SPS 1.0.2.3] ...also on a placeable's fitting (water tanks)
    local icOwner = c.isVehicleSide and c.object or c.placeable
    if not orig and icOwner ~= nil and SPSInteractiveControl ~= nil and SPSInteractiveControl.owns ~= nil
       and SPSInteractiveControl.owns(icOwner, "SPS_LIQUID_VALVE", c.id) then return false end
    -- [SPS 1.0.2.0] the fitting's valve is reachable at ANY time in pipe mode - pipe or no pipe, connected or not
    -- (William 2026-11-02: "the valves can be opened with or without a pipe connected or a complete connection"); with
    -- "Pipe leakage" on an open valve leaks the barn onto the ground (SPSM_Leaks)
    local n = anchorNode(c)
    if n == nil then return false end
    if c.isVehicleSide and c.object ~= nil and c.object.getRootVehicle ~= nil then
        local root = c.object:getRootVehicle()
        if root ~= nil and root.getIsActiveForInput ~= nil and root:getIsActiveForInput(true) then return false end
    end
    local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
    local cx, cy, cz = getWorldTranslation(n)
    if MathUtil.vector3Length(px - cx, py - cy, pz - cz) > SPSLaneValveActivatable.RADIUS then return false end
    self.activateText = g_i18n:getText(c.ballValveOpen and "action_spsFittingValveClose" or "action_spsFittingValveOpen")
    -- [SPS 1.0.2.1] dosing bowser: four valves on one machine - say which ("Open valve (IBC 1)")
    local label = c.doseRole ~= nil and g_slurryPipeManager.doseFittingLabel ~= nil and g_slurryPipeManager:doseFittingLabel(c) or nil
    if orig then
        local mgr = g_slurryPipeManager
        local on = c.isConnected
        if c.doseRole == "CHEM" then
            on = c.doseLink ~= nil
            if not on then
                local cS = mgr.doseFindIbcInReach ~= nil and mgr:doseFindIbcInReach(c) or nil
                if cS == nil then return false end
                local ibc = cS.sourceEntry.vehicle
                if label ~= nil and ibc ~= nil and ibc.getName ~= nil then label = label .. " - " .. tostring(ibc:getName()) end
            end
        elseif not on then
            -- water in / sprayer out: one at a time, and something this fitting may meet must be in range
            local entry = mgr:getLiquidLaneVehicleEntry(c.object)
            for _, o in ipairs(entry ~= nil and entry.couplings or {}) do
                if o ~= c and o.isConnected then return false end
            end
            if mgr:findOverlappingLiquidLaneCoupler(c) == nil then return false end
        end
        self.activateText = g_i18n:getText(on and "action_spsDisconnectPipe" or "action_spsConnectPipe")
    end
    if label ~= nil then self.activateText = self.activateText .. " (" .. label .. ")" end
    return true
end

function SPSLaneValveActivatable:getDistance(posX, posY, posZ)
    local n = anchorNode(self.coupling)
    if n == nil then return math.huge end
    local cx, cy, cz = getWorldTranslation(n)
    local d = MathUtil.vector3Length(posX - cx, posY - cy, posZ - cz)
    -- [SPS 1.0.2.0] a bare fitting's valve prompt yields to any other prompt at the same spot (nearest wins)
    if self.coupling ~= nil and self.coupling.physPipe == nil and g_slurryPipeManager ~= nil and g_slurryPipeManager.physicalPipesEnabled == true then d = d + 0.5 end
    return d
end

function SPSLaneValveActivatable:activate() end
function SPSLaneValveActivatable:deactivate() end
function SPSLaneValveActivatable:update(dt) end

function SPSLaneValveActivatable:run()
    local mgr, c = g_slurryPipeManager, self.coupling
    if mgr ~= nil and c ~= nil and mgr.physicalPipesEnabled ~= true then   -- [SPS 1.0.2.1] original mode, dosing bowser
        if c.doseRole == "CHEM" then
            if mgr.onDoseOrigToggle ~= nil then mgr:onDoseOrigToggle(c) end
        elseif c.doseRole ~= nil then
            if c.isConnected then mgr:onLiquidLaneDisconnect(c.object, c) else mgr:onLiquidLaneConnect(c.object, c) end
        end
        return
    end
    if g_slurryPipeManager ~= nil and g_slurryPipeManager.onLaneFittingValveToggle ~= nil then
        g_slurryPipeManager:onLaneFittingValveToggle(self.coupling)
    end
end
