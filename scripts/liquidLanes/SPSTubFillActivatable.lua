-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
-- Version: 1.0.2.1

-- SPSTubFillActivatable.lua
-- [SPS 1.0.2.1] "Fill <tub> from <IBC>" (William 2026-12-07: "when we have an empty tub we can then fill it from an
-- IBC, we stand within range of an IBC press a button and it fills").
-- William, same day: "we have to have a tub in hand then stand within 1.5m of an IBC and press the button" (later: wider).
-- Prompt for a hand tub (SPSM_IBC registerHandTub) HELD IN THE HANDS (HandToolHands:getHeldItem, HandToolHands.lua:365)
-- while the player stands within PLAYER_RANGE of an SPS source vehicle (IBC) holding a product the tub accepts.
-- R starts a steady server-side transfer IBC -> tub; R again stops it; it ends by itself when the tub is full, the
-- IBC is empty or the tub leaves SERVER_RANGE (walked off). No charge: the liquid was paid for in the IBC.
-- Fill unit calls verified in FillUnit.lua (716, 800, 835, 1160).

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSTubFillActivatable 1.0.2.1 loaded") end

SPSTubFillActivatable = {}
SPSTubFillActivatable.__index = SPSTubFillActivatable
SPSTubFillActivatable.PLAYER_RANGE  = 2.5    -- metres on the ground, player -> IBC root (client prompt; 1.5 was too tight, William 2026-12-07)
SPSTubFillActivatable.HEIGHT_RANGE  = 2.5    -- metres up / down, so an IBC on a trailer deck still counts
SPSTubFillActivatable.SERVER_RANGE  = 4.5    -- metres, held tub -> IBC root (server: PLAYER_RANGE + arm's length + margin)
SPSTubFillActivatable.RATE          = 5      -- litres per second
SPSTubFillActivatable.MIN_LITRES    = 0.001
SPSTubFillActivatable.activeFills   = {}     -- server: [tub] = { litres = moved so far }

local function alive(vehicle)
    return vehicle ~= nil and not vehicle.isDeleted and vehicle.rootNode ~= nil and vehicle.rootNode ~= 0 and entityExists(vehicle.rootNode)
end

-- The nearest IBC that holds something this tub can take, within `range` (on the ground) of the point x, y, z:
-- the client asks from the player's feet (PLAYER_RANGE), the server from the tub (SERVER_RANGE).
-- returns ibc, ibcFillUnit, fillType, tubFillUnit
function SPSTubFillActivatable.findSource(tub, tx, ty, tz, range)
    local mgr = g_slurryPipeManager
    if mgr == nil or not alive(tub) or tub.getFillUnits == nil then return nil end
    local best, bestFui, bestFt, bestTubFui, bestDist = nil, nil, nil, nil, range
    -- [SPS 2026-12-12] another hand tub is a source too (William: "need to be able to load them from other tubs"):
    -- the tub in the hands is filled from the tub standing next to you. IBCs first, then tubs (same shape of entry).
    local sources = {}
    for _, e in ipairs(mgr.registeredSprayerPlaceables or {}) do table.insert(sources, e) end
    for other, _ in pairs(mgr.registeredHandTubs or {}) do
        if other ~= tub then table.insert(sources, { object = other, isSourceVehicle = true }) end
    end
    for _, e in ipairs(sources) do
        local ibc = e.object
        if e.isSourceVehicle and ibc ~= tub and alive(ibc) and ibc.getFillUnitFillLevel ~= nil then
            local ix, iy, iz = getWorldTranslation(ibc.rootNode)
            local dist = MathUtil.vector2Length(tx - ix, tz - iz)
            if dist <= bestDist and math.abs(ty - iy) <= SPSTubFillActivatable.HEIGHT_RANGE then
                local fui = (e.sourceEntry ~= nil and e.sourceEntry.fillUnitIndex) or 1
                local ft  = ibc:getFillUnitFillType(fui)
                if ft ~= nil and ft ~= FillType.UNKNOWN and (ibc:getFillUnitFillLevel(fui) or 0) > SPSTubFillActivatable.MIN_LITRES then
                    for i, _ in ipairs(tub:getFillUnits()) do
                        if tub:getFillUnitSupportsFillType(i, ft) and tub:getFillUnitAllowsFillType(i, ft)
                           and (tub:getFillUnitFreeCapacity(i, ft) or 0) > SPSTubFillActivatable.MIN_LITRES then
                            best, bestFui, bestFt, bestTubFui, bestDist = ibc, fui, ft, i, dist
                            break
                        end
                    end
                end
            end
        end
    end
    return best, bestFui, bestFt, bestTubFui
end

function SPSTubFillActivatable.new(vehicle)
    local self = setmetatable({}, SPSTubFillActivatable)
    self.vehicle      = vehicle
    self.activateText = ""
    return self
end

function SPSTubFillActivatable:delete()
    SPSTubFillActivatable.activeFills[self.vehicle] = nil
    if g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        g_currentMission.activatableObjectsSystem:removeActivatable(self)
    end
end

-- Tub in hand at an IBC that cannot fill it: the prompt still shows, and R says why (William 2026-12-07 stood at an
-- EMPTY fertiliser IBC and at a herbicide IBC with a fertiliser-only canister: no prompt, no reason; log 21:28).
-- returns ibc, reason text
function SPSTubFillActivatable.findBlocked(tub, px, py, pz)
    local mgr = g_slurryPipeManager
    local best, bestReason, bestDist = nil, nil, SPSTubFillActivatable.PLAYER_RANGE
    for _, e in ipairs(mgr ~= nil and mgr.registeredSprayerPlaceables or {}) do
        local ibc = e.object
        if e.isSourceVehicle and ibc ~= tub and alive(ibc) and ibc.getFillUnitFillLevel ~= nil then
            local ix, iy, iz = getWorldTranslation(ibc.rootNode)
            local dist = MathUtil.vector2Length(px - ix, pz - iz)
            if dist <= bestDist and math.abs(py - iy) <= SPSTubFillActivatable.HEIGHT_RANGE then
                local fui = (e.sourceEntry ~= nil and e.sourceEntry.fillUnitIndex) or 1
                local ft  = ibc:getFillUnitFillType(fui)
                local reason
                if ft == nil or ft == FillType.UNKNOWN or (ibc:getFillUnitFillLevel(fui) or 0) <= SPSTubFillActivatable.MIN_LITRES then
                    reason = string.format(g_i18n:getText("sps_tubFillSourceEmpty"), ibc:getName())
                else
                    local full, product = true, g_fillTypeManager:getFillTypeTitleByIndex(ft) or "?"
                    for i, _ in ipairs(tub:getFillUnits()) do
                        if (tub:getFillUnitFreeCapacity(i, ft) or 0) > SPSTubFillActivatable.MIN_LITRES then full = false end
                    end
                    if full then
                        reason = string.format(g_i18n:getText("sps_tubFillTubFull"), tub:getName())
                    else
                        reason = string.format(g_i18n:getText("sps_tubFillWrongProduct"), tub:getName(), product)
                    end
                end
                best, bestReason, bestDist = ibc, reason, dist
            end
        end
    end
    return best, bestReason
end

function SPSTubFillActivatable:getIsActivatable()
    local v = self.vehicle
    if g_localPlayer == nil or g_currentMission == nil or not alive(v) then return false end
    if g_currentMission.accessHandler ~= nil and not g_currentMission.accessHandler:canPlayerAccess(v) then return false end
    -- only the tub in this player's hands
    local hands = g_localPlayer.hands
    local held  = hands ~= nil and hands.getHeldItem ~= nil and hands:getHeldItem() or nil
    if held == nil or g_currentMission:getNodeObject(held) ~= v then return false end
    local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
    self.blockedReason = nil
    local ibc = SPSTubFillActivatable.findSource(v, px, py, pz, SPSTubFillActivatable.PLAYER_RANGE)
    if ibc == nil then
        ibc, self.blockedReason = SPSTubFillActivatable.findBlocked(v, px, py, pz)
        if ibc == nil then return false end
    end
    self.activateText = string.format(g_i18n:getText("action_spsFillTub"), v:getName(), ibc:getName())
    return true
end

function SPSTubFillActivatable:getDistance(posX, posY, posZ)
    if not alive(self.vehicle) then return math.huge end
    local cx, cy, cz = getWorldTranslation(self.vehicle.rootNode)
    return MathUtil.vector3Length(posX - cx, posY - cy, posZ - cz)
end

function SPSTubFillActivatable:activate() end
function SPSTubFillActivatable:deactivate() end

-- Two keys while this prompt is the current one (William 2026-12-07 "shift r will remove and r will fill"):
-- R (ACTIVATE_OBJECT) fills, Ctrl+R (SPS_REMOVE_EMPTY, was Shift+R) removes the tub while it is empty.
function SPSTubFillActivatable:registerCustomInput(inputContext)
    self._eventIds = {}
    local _, fillId = g_inputBinding:registerActionEvent(InputAction.ACTIVATE_OBJECT, self,
        function(target, actionName, inputValue)
            if inputValue > 0 then target:run() end
        end,
        false, true, false, true, nil, true, false)
    if fillId ~= nil then
        g_inputBinding:setActionEventText(fillId, self.activateText)
        g_inputBinding:setActionEventTextPriority(fillId, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(fillId, true)
        self._eventIds.fill = fillId
    end
    if SPSEmptyContainerActivatable ~= nil and InputAction.SPS_REMOVE_EMPTY ~= nil then
        local _, removeId = g_inputBinding:registerActionEvent(InputAction.SPS_REMOVE_EMPTY, self,
            function(target, actionName, inputValue)
                if inputValue > 0 then SPSEmptyContainerActivatable.ask(target.vehicle, {}) end
            end,
            false, true, false, true, nil, true, false)
        if removeId ~= nil then
            g_inputBinding:setActionEventTextPriority(removeId, GS_PRIO_HIGH)
            self._eventIds.remove = removeId
        end
    end
    self:update(0)
end

function SPSTubFillActivatable:removeCustomInput()
    for _, id in pairs(self._eventIds or {}) do
        g_inputBinding:removeActionEvent(id)
    end
    self._eventIds = nil
end

function SPSTubFillActivatable:update(dt)
    local ids = self._eventIds
    if ids == nil then return end
    if ids.fill ~= nil then g_inputBinding:setActionEventText(ids.fill, self.activateText) end
    if ids.remove ~= nil then
        local can = SPSEmptyContainerActivatable.canRemove(self.vehicle, {})
        if can then
            g_inputBinding:setActionEventText(ids.remove, string.format(g_i18n:getText("action_spsRemoveEmpty"), self.vehicle:getName()))
        end
        g_inputBinding:setActionEventActive(ids.remove, can)
        g_inputBinding:setActionEventTextVisibility(ids.remove, can)
    end
end

function SPSTubFillActivatable:run()
    if self.blockedReason ~= nil then
        g_currentMission:showBlinkingWarning(self.blockedReason, 3000)
        return
    end
    SPSTubFillEvent.sendEvent(self.vehicle)
end

-- ---------------------------------------------------------------------------
-- Server side
-- ---------------------------------------------------------------------------
-- The filling tub fell out of the hand part full (William 2026-12-07, log 21:37-21:38, 100 l). The hand's hold joint
-- is built once at pick-up from the mass the item has THEN: springs mass * 60, break force 4 * mass * 40
-- (HandToolHands.lua:645-664) - an empty canister's joint breaks long before 100 kg. At fill start (server) the joint
-- is rebuilt once, sized for the FULL tub; calculateItemMass answers the full mass for that one call.
if HandToolHands ~= nil and not SPSTubFillActivatable._massHooked then
    SPSTubFillActivatable._massHooked = true
    local origMass = HandToolHands.calculateItemMass
    HandToolHands.calculateItemMass = function(itemNode)
        local o = SPSTubFillActivatable._massOverride
        if o ~= nil and o.node == itemNode then return o.mass end
        return origMass(itemNode)
    end
end

function SPSTubFillActivatable.strengthenHold(tub, ft, tubFui)
    local mgr = g_slurryPipeManager
    local rec = mgr ~= nil and mgr.registeredHandTubs ~= nil and mgr.registeredHandTubs[tub] or nil
    local hands = rec ~= nil and rec.heldBy or nil
    if hands == nil or hands.isDeleted or hands.spec_hands == nil or hands.getHeldItem == nil then return end
    local spec = hands.spec_hands
    if hands:getHeldItem() ~= tub.rootNode or spec.heldItemJointId == nil then return end
    local desc     = g_fillTypeManager:getFillTypeByIndex(ft)
    local perLitre = desc ~= nil and desc.massPerLiter or 0.001
    local fullMass = (tub:getTotalMass() or 0) + (tub:getFillUnitFreeCapacity(tubFui, ft) or 0) * perLitre
    removeJoint(spec.heldItemJointId)
    spec.heldItemJointId = nil
    SPSTubFillActivatable._massOverride = { node = tub.rootNode, mass = fullMass }
    hands:createItemJoint()
    SPSTubFillActivatable._massOverride = nil
    spsInfo(string.format("[SPS TUB] hold joint rebuilt for the full tub (%.3f t): %s", fullMass, tostring(tub.configFileName)))
end

-- R on a tub: start, or stop a fill that is running
function SPSTubFillActivatable.serverToggle(tub)
    local mgr = g_slurryPipeManager
    if g_server == nil or mgr == nil or not alive(tub) then return end
    if mgr.registeredHandTubs == nil or mgr.registeredHandTubs[tub] == nil then return end
    local fills = SPSTubFillActivatable.activeFills
    if fills[tub] ~= nil then
        SPSTubFillActivatable.serverStop(tub, "stopped by the player")
        return
    end
    local tx, ty, tz = getWorldTranslation(tub.rootNode)
    local ibc, _, ft, tubFui = SPSTubFillActivatable.findSource(tub, tx, ty, tz, SPSTubFillActivatable.SERVER_RANGE)
    if ibc == nil then return end
    SPSTubFillActivatable.strengthenHold(tub, ft, tubFui)
    fills[tub] = { litres = 0 }
    print(string.format("[SPS TUB] filling %s from %s", tostring(tub.configFileName), tostring(ibc.configFileName)))
end

function SPSTubFillActivatable.serverStop(tub, reason)
    local fill = SPSTubFillActivatable.activeFills[tub]
    if fill == nil then return end
    SPSTubFillActivatable.activeFills[tub] = nil
    print(string.format("[SPS TUB] fill ended (%s): %.1f l into %s", tostring(reason), fill.litres, tostring(tub.configFileName)))
end

-- every frame from SPSMod:update (no-op while nothing is filling)
function SPSTubFillActivatable.serverUpdate(dt)
    if g_server == nil or next(SPSTubFillActivatable.activeFills) == nil then return end
    local ended = nil
    for tub, fill in pairs(SPSTubFillActivatable.activeFills) do
        local reason = nil
        local ibc, fui, ft, tubFui = nil, nil, nil, nil
        if alive(tub) then
            local tx, ty, tz = getWorldTranslation(tub.rootNode)
            ibc, fui, ft, tubFui = SPSTubFillActivatable.findSource(tub, tx, ty, tz, SPSTubFillActivatable.SERVER_RANGE)
        end
        if ibc == nil then
            reason = "tub full, IBC empty or out of range"
        else
            local want  = math.min(SPSTubFillActivatable.RATE * dt * 0.001, ibc:getFillUnitFillLevel(fui) or 0)
            local moved = tub:addFillUnitFillLevel(tub:getOwnerFarmId(), tubFui, want, ft, ToolType.UNDEFINED, nil) or 0
            if moved > 0 then
                ibc:addFillUnitFillLevel(ibc:getOwnerFarmId(), fui, -moved, ft, ToolType.UNDEFINED, nil)
                fill.litres = fill.litres + moved
            else
                reason = "tub took nothing"
            end
        end
        if reason ~= nil then
            ended = ended or {}
            ended[tub] = reason
        end
    end
    for tub, reason in pairs(ended or {}) do
        SPSTubFillActivatable.serverStop(tub, reason)
    end
end

SPSTubFillEvent = {}
SPSTubFillEvent_mt = Class(SPSTubFillEvent, Event)
InitEventClass(SPSTubFillEvent, "SPSTubFillEvent")

function SPSTubFillEvent.emptyNew()
    return Event.new(SPSTubFillEvent_mt)
end

function SPSTubFillEvent.new(object)
    local self = SPSTubFillEvent.emptyNew()
    self.object = object
    return self
end

function SPSTubFillEvent:readStream(streamId, connection)
    self.object = NetworkUtil.readNodeObject(streamId)
    self:run(connection)
end

function SPSTubFillEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.object)
end

-- client -> server only: the fill levels reach every client through the vehicles' own sync
function SPSTubFillEvent:run(connection)
    if not connection:getIsServer() then SPSTubFillActivatable.serverToggle(self.object) end
end

function SPSTubFillEvent.sendEvent(object)
    if g_server ~= nil then
        SPSTubFillActivatable.serverToggle(object)
    else
        g_client:getServerConnection():sendEvent(SPSTubFillEvent.new(object))
    end
end
