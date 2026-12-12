-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
-- Version: 1.0.2.1

-- SPSEmptyContainerActivatable.lua
-- [SPS 1.0.2.1] "Remove empty <IBC>" (William 2026-12-07: "stand at the IBC and choose remove empty IBC").
-- With "keep empty IBCs" on, an empty IBC never leaves the map: the shop's sell trigger only lists vehicles that
-- answer getShowInVehiclesOverview() (VehicleSellingPoint.lua:88) and Pallet answers false (Pallet.lua:357).
-- Walk-up prompt on foot at an SPS source vehicle (IBC) that is EMPTY and has nothing on its coupler; a yes / no
-- question, then the server deletes it (the same Vehicle:delete() FillUnit runs for removeVehicleIfEmpty,
-- FillUnit.lua:1269). No refund. Hand tubs (SPSM_IBC registerHandTub) use the same prompt with an empty coupling list.
-- Key: its own action SPS_REMOVE_EMPTY (Ctrl+R; first Shift+R, moved for a key conflict), William 2026-12-07 "r will fill" - R alone
-- (ACTIVATE_OBJECT) fills a held tub (SPSTubFillActivatable, which also offers this Ctrl+R on its own tub).

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSEmptyContainerActivatable 1.0.2.1 loaded") end

SPSEmptyContainerActivatable = {}
SPSEmptyContainerActivatable.__index = SPSEmptyContainerActivatable
SPSEmptyContainerActivatable.RADIUS       = 2.5   -- metres from the container's root
SPSEmptyContainerActivatable.YIELD        = 0.75  -- added to its distance: any other prompt at the same spot wins
SPSEmptyContainerActivatable.EMPTY_LITRES = 0.001

local function alive(vehicle)
    return vehicle ~= nil and not vehicle.isDeleted and vehicle.rootNode ~= nil and vehicle.rootNode ~= 0 and entityExists(vehicle.rootNode)
end

-- empty, and nothing plugged / connected / linked on any of its couplers. Same test on the client (prompt) and the server.
function SPSEmptyContainerActivatable.canRemove(vehicle, couplings)
    if not alive(vehicle) or vehicle.getFillUnits == nil then return false end
    for i, _ in ipairs(vehicle:getFillUnits()) do
        if (vehicle:getFillUnitFillLevel(i) or 0) > SPSEmptyContainerActivatable.EMPTY_LITRES then return false end
    end
    for _, c in ipairs(couplings or {}) do
        if c.isConnected or c.physPipe ~= nil or c.doseLinkOf ~= nil then return false end
    end
    return true
end

function SPSEmptyContainerActivatable.new(vehicle, couplings)
    local self = setmetatable({}, SPSEmptyContainerActivatable)
    self.vehicle      = vehicle
    self.couplings    = couplings
    self.activateText = ""
    return self
end

function SPSEmptyContainerActivatable:delete()
    if g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        g_currentMission.activatableObjectsSystem:removeActivatable(self)
    end
end

function SPSEmptyContainerActivatable:getIsActivatable()
    local v = self.vehicle
    if g_localPlayer == nil or g_currentMission == nil or not alive(v) then return false end
    if g_currentMission.accessHandler ~= nil and not g_currentMission.accessHandler:canPlayerAccess(v) then return false end
    local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
    local cx, cy, cz = getWorldTranslation(v.rootNode)
    if MathUtil.vector3Length(px - cx, py - cy, pz - cz) > SPSEmptyContainerActivatable.RADIUS then return false end
    if not SPSEmptyContainerActivatable.canRemove(v, self.couplings) then return false end
    self.activateText = string.format(g_i18n:getText("action_spsRemoveEmpty"), v:getName())
    return true
end

function SPSEmptyContainerActivatable:getDistance(posX, posY, posZ)
    if not alive(self.vehicle) then return math.huge end
    local cx, cy, cz = getWorldTranslation(self.vehicle.rootNode)
    return MathUtil.vector3Length(posX - cx, posY - cy, posZ - cz) + SPSEmptyContainerActivatable.YIELD
end

function SPSEmptyContainerActivatable:activate() end
function SPSEmptyContainerActivatable:deactivate() end
function SPSEmptyContainerActivatable:update(dt) end

function SPSEmptyContainerActivatable:run()
    SPSEmptyContainerActivatable.ask(self.vehicle, self.couplings)
end

-- own key instead of the activatable system's R (ActivatableObjectsSystem.lua:registerInput skips R when this exists)
function SPSEmptyContainerActivatable:registerCustomInput(inputContext)
    local _, id = g_inputBinding:registerActionEvent(InputAction.SPS_REMOVE_EMPTY, self,
        function(target, actionName, inputValue)
            if inputValue > 0 then target:run() end
        end,
        false, true, false, true, nil, true, false)
    self._eventId = id
    if id ~= nil then
        g_inputBinding:setActionEventText(id, self.activateText)
        g_inputBinding:setActionEventTextPriority(id, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(id, true)
    end
end

function SPSEmptyContainerActivatable:removeCustomInput()
    if self._eventId ~= nil then
        g_inputBinding:removeActionEvent(self._eventId)
        self._eventId = nil
    end
end

-- the yes / no question, then the request to the server
function SPSEmptyContainerActivatable.ask(v, couplings)
    if not SPSEmptyContainerActivatable.canRemove(v, couplings) then return end
    if YesNoDialog == nil or YesNoDialog.show == nil then
        SPSEmptyContainerRemoveEvent.sendEvent(v)
        return
    end
    -- YesNoDialog.show(callback, target, text, title, yesText, noText): target nil -> callback(yes)
    YesNoDialog.show(function(yes)
        if yes then SPSEmptyContainerRemoveEvent.sendEvent(v) end
    end, nil, string.format(g_i18n:getText("sps_removeEmptyAsk"), v:getName()), g_i18n:getText("sps_removeEmptyTitle"))
end

-- ---------------------------------------------------------------------------
-- Server side
-- ---------------------------------------------------------------------------
function SPSEmptyContainerActivatable.serverRemove(vehicle)
    if g_server == nil or g_slurryPipeManager == nil or not alive(vehicle) then return false end
    local couplings = nil
    for _, e in ipairs(g_slurryPipeManager.registeredSprayerPlaceables or {}) do
        if e.object == vehicle and e.isSourceVehicle then couplings = e.couplings break end
    end
    if couplings == nil and g_slurryPipeManager.registeredHandTubs ~= nil and g_slurryPipeManager.registeredHandTubs[vehicle] ~= nil then
        couplings = {}   -- a hand tub: no couplers
    end
    if couplings == nil or not SPSEmptyContainerActivatable.canRemove(vehicle, couplings) then
        print(string.format("[SPS] remove empty container REFUSED (not an SPS IBC / hand tub, not empty, or a pipe is on it): %s", tostring(vehicle.configFileName)))
        return false
    end
    print(string.format("[SPS] empty container removed by the player: %s", tostring(vehicle.configFileName)))
    vehicle:delete()
    return true
end

SPSEmptyContainerRemoveEvent = {}
SPSEmptyContainerRemoveEvent_mt = Class(SPSEmptyContainerRemoveEvent, Event)
InitEventClass(SPSEmptyContainerRemoveEvent, "SPSEmptyContainerRemoveEvent")

function SPSEmptyContainerRemoveEvent.emptyNew()
    return Event.new(SPSEmptyContainerRemoveEvent_mt)
end

function SPSEmptyContainerRemoveEvent.new(object)
    local self = SPSEmptyContainerRemoveEvent.emptyNew()
    self.object = object
    return self
end

function SPSEmptyContainerRemoveEvent:readStream(streamId, connection)
    self.object = NetworkUtil.readNodeObject(streamId)
    self:run(connection)
end

function SPSEmptyContainerRemoveEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.object)
end

-- client -> server only: the deletion itself reaches every client through the vehicle's own removal
function SPSEmptyContainerRemoveEvent:run(connection)
    if not connection:getIsServer() then SPSEmptyContainerActivatable.serverRemove(self.object) end
end

function SPSEmptyContainerRemoveEvent.sendEvent(object)
    if g_server ~= nil then
        SPSEmptyContainerActivatable.serverRemove(object)
    else
        g_client:getServerConnection():sendEvent(SPSEmptyContainerRemoveEvent.new(object))
    end
end
