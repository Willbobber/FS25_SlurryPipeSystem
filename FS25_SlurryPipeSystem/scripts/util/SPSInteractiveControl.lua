-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
--
-- SPSInteractiveControl.lua  [SPS 1.0.1.8_ICcontrolTest - test build, not a release yet]
--
-- Interactive Control (FS25_interactiveControl, VertexDezign) support: IC functions a vehicle's IC config can use as
-- a cab / exterior button, each doing exactly what the SPS key does (same handler, same gates and warnings):
--   SPS_TOGGLE_PUMP               pump / PTO on-off    SlurryPipeManager:togglePump
--   SPS_TOGGLE_DIRECTION          fill <-> discharge   SlurryPipeManager:onActionToggleDirection
--   SPS_TOGGLE_FLOW               flow valve           SlurryPipeManager:onActionToggleFlow     (fill-arm / conduit vehicles)
--   SPS_TOGGLE_SPREADER           spreader valve       SlurryPipeManager:onActionToggleSpreader (spreader tankers)
--   SPS_PUMPMIXER_VALVE           tower mixer valve    SlurryPipeManager:onActionToggleFlow     (pump mixers)
--   SPS_ENGAGE_AGITATOR           fixed agitator PTO   SPSFixedAgitator.requestEngage           (tractor on an agitator)
--   SPS_TOGGLE_ANIMATION_SPRAYER  sprayer cover        SPSSprayerPumpControl:_onAnimToggle      (pipe not connected)
-- Used in a vehicle XML like any IC function:  <function name="SPS_TOGGLE_PUMP"/>
--
-- IC API (TobiasF92/FS25_interactiveControl, src/misc/InteractiveFunctions.lua + InteractiveActorFunction.lua):
--   InteractiveFunctions.addFunction(name, { posFunc, negFunc?, updateFunc?, isBlockedFunc? })
--   posFunc(target, data, noEventSend) when the IC state goes on, negFunc when it goes off (default = posFunc);
--   noEventSend = IC replaying the state on another machine -> do nothing, SPS sends its own events.
--   updateFunc(target) -> bool keeps the IC state in step with SPS.  isBlockedFunc(target) -> TRUE = usable.
-- The IC target is the vehicle that carries the IC config (often the TRACTOR): the SPS vehicle is looked up in the
-- whole attached combination. Registered in SPSMod:loadMap, before any vehicle loads. Without IC: nothing happens.

SPSInteractiveControl = {}
SPSInteractiveControl.MOD_NAME = "FS25_interactiveControl"

-- every vehicle of target's combination (target first)
local function combination(target)
    local list = { target }
    local root = target ~= nil and target.getRootVehicle ~= nil and target:getRootVehicle() or nil
    for _, v in ipairs((root ~= nil and root.getChildVehicles ~= nil and root:getChildVehicles()) or {}) do
        if v ~= target then table.insert(list, v) end
    end
    return list
end

-- The SPS vehicle an IC button on `target` drives: the first SPS-registered vehicle of the combination (target
-- first) that passes pred; spreader implements excluded (their tanker drives them).
local function spsVehicleFor(target, pred)
    local mgr = g_slurryPipeManager
    if mgr == nil or target == nil then return nil end
    for _, v in ipairs(combination(target)) do
        if mgr:isRegistered(v) and not mgr:isSpreaderImplement(v) and (pred == nil or pred(v)) then
            return v
        end
    end
    return nil
end

local function isAI(v)
    return SlurryPipeSystemOverride ~= nil and SlurryPipeSystemOverride.isAIControlled ~= nil
        and SlurryPipeSystemOverride.isAIControlled(v)
end

function SPSInteractiveControl.register()
    if g_modIsLoaded == nil or not g_modIsLoaded[SPSInteractiveControl.MOD_NAME] then return end
    local env = _G[SPSInteractiveControl.MOD_NAME]
    local icf = env ~= nil and env.InteractiveFunctions or nil
    if icf == nil or icf.addFunction == nil then
        print("[SPS] WARNING: Interactive Control is loaded but its InteractiveFunctions were not found - SPS IC functions not added")
        return
    end
    -- the manager is created LATER in loadMap (and replaced on every map load): always use the live one at call time
    local function M() return g_slurryPipeManager end

    local function add(name, def)
        -- a second savegame load in the same session: IC keeps its table, SPS's entry is already there
        if icf.getFunctionData ~= nil and icf.getFunctionData(name) ~= nil then return end
        if icf.addFunction(name, def) then
            spsInfo("[SPS] Interactive Control function " .. name .. " added")
        end
    end

    -- A two-state control on an SPS vehicle. On = want true. pred(v) picks the vehicle of the combination that has
    -- this control (same gate as the key's registration), isOn(v) reads the state, toggle(v) is the key's handler
    -- (it only flips, so it is called only when the state differs from what IC asks for). blocked(v) = extra gate.
    local function addToggle(name, pred, isOn, toggle, blocked)
        local function set(target, want, noEventSend)
            if noEventSend then return end
            local v = spsVehicleFor(target, pred)
            if v == nil or isAI(v) then return end
            if isOn(v) ~= want then toggle(v) end
        end
        add(name, {
            posFunc = function(target, data, noEventSend) set(target, true,  noEventSend) end,
            negFunc = function(target, data, noEventSend) set(target, false, noEventSend) end,
            updateFunc = function(target, data)
                local v = spsVehicleFor(target, pred)
                if v == nil then return nil end
                return isOn(v)
            end,
            isBlockedFunc = function(target, data)
                local v = spsVehicleFor(target, pred)
                return v ~= nil and not isAI(v) and (blocked == nil or not blocked(v))
            end,
        })
    end

    local function stateFlag(field)
        return function(v)
            local s = M():getVehicleState(v)
            return s ~= nil and s[field] == true
        end
    end

    -- pump: on = running. Same rule as the cab prompt text (init.lua spsRegisterSlurryControlsFor).
    addToggle("SPS_TOGGLE_PUMP", nil,
        function(v)
            if M():vehicleHasSpreader(v) then return stateFlag("pumpRunning")(v) end
            return v.getIsTurnedOn ~= nil and v:getIsTurnedOn() or false
        end,
        function(v) M():togglePump(v) end)

    -- direction: on = discharge, off = fill. Valve must be closed / hydraulics connected (the handler warns).
    -- Not blocked for tankers with an outside <directionControl>: an IC click point is usually an OUTDOOR control
    -- on the tanker itself, i.e. the same kind of control as the outside node (the cab-key suppression in init.lua
    -- does not apply to it).
    addToggle("SPS_TOGGLE_DIRECTION", nil,
        function(v)
            local s = M():getVehicleState(v)
            return s ~= nil and s.direction == SPS_DIRECTION_DISCHARGE
        end,
        function(v) M():onActionToggleDirection(v) end)

    -- flow valve: on = open. The cab key exists for fill-arm and conduit (PTO pump) vehicles (init.lua).
    addToggle("SPS_TOGGLE_FLOW",
        function(v) return (M():vehicleHasFillArms(v) or M():isVehicleConduit(v)) and not M():isVehiclePumpMixer(v) end,
        stateFlag("valveOpen"),
        function(v) M():onActionToggleFlow(v) end)

    -- spreader valve: on = open (spreading). Spreader tankers, not front mounts (init.lua).
    addToggle("SPS_TOGGLE_SPREADER",
        function(v) return M():vehicleHasSpreader(v) and not (M().isFrontMountVehicle ~= nil and M():isFrontMountVehicle(v)) end,
        stateFlag("spreaderValveOpen"),
        function(v) M():onActionToggleSpreader(v) end)

    -- tower mixer valve: on = open (SPSPumpMixerControl key, same handler as the flow valve)
    addToggle("SPS_PUMPMIXER_VALVE",
        function(v) return M():isVehiclePumpMixer(v) end,
        stateFlag("valveOpen"),
        function(v) M():onActionToggleFlow(v) end)

    -- fixed lagoon agitator PTO: on = engaged. A vehicle of the combination (the tractor) must be connected to an
    -- agitator (SPSFixedAgitator.onCabEngageEvent). requestEngage sends its own MP event from a client.
    local function connectedAgitator(target)
        for _, v in ipairs(combination(target)) do
            for _, pEntry in ipairs((M() ~= nil and M().registeredPlaceables) or {}) do
                local fa = pEntry.fixedAgitator
                if fa ~= nil and fa.connectedVehicle == v then return pEntry, fa end
            end
        end
        return nil, nil
    end
    local function setAgitator(target, want, noEventSend)
        if noEventSend or SPSFixedAgitator == nil then return end
        local pEntry, fa = connectedAgitator(target)
        if pEntry ~= nil and (fa.ptoEngaged == true) ~= want then
            SPSFixedAgitator.requestEngage(pEntry.placeable, want)
        end
    end
    add("SPS_ENGAGE_AGITATOR", {
        posFunc = function(target, data, noEventSend) setAgitator(target, true,  noEventSend) end,
        negFunc = function(target, data, noEventSend) setAgitator(target, false, noEventSend) end,
        updateFunc = function(target, data)
            local _, fa = connectedAgitator(target)
            if fa == nil then return nil end
            return fa.ptoEngaged == true
        end,
        isBlockedFunc = function(target, data)
            return connectedAgitator(target) ~= nil
        end,
    })

    -- sprayer cover: on = open. The sprayer's walk-up pump control plays its coupling's cover animation, only while
    -- the pipe is NOT connected (SPSSprayerPumpControl:_onAnimToggle).
    local function sprayerCover(target)
        if M() == nil or M().getSprayerVehicleEntry == nil then return nil, nil end
        for _, v in ipairs(combination(target)) do
            local entry = M():getSprayerVehicleEntry(v)
            local pc = entry ~= nil and entry.pumpControls ~= nil and entry.pumpControls[1] or nil
            local ctrl = pc ~= nil and pc.activatable or nil
            local c = ctrl ~= nil and ctrl._getCoupling ~= nil and ctrl:_getCoupling() or nil
            if c ~= nil and c.loadAnimationName ~= nil then return ctrl, c end
        end
        return nil, nil
    end
    local function setCover(target, want, noEventSend)
        if noEventSend then return end
        local ctrl, c = sprayerCover(target)
        if ctrl ~= nil and not c.isConnected and (c.loadAnimPlayed == true) ~= want then
            ctrl:_onAnimToggle()
        end
    end
    add("SPS_TOGGLE_ANIMATION_SPRAYER", {
        posFunc = function(target, data, noEventSend) setCover(target, true,  noEventSend) end,
        negFunc = function(target, data, noEventSend) setCover(target, false, noEventSend) end,
        updateFunc = function(target, data)
            local _, c = sprayerCover(target)
            if c == nil then return nil end
            return c.loadAnimPlayed == true
        end,
        isBlockedFunc = function(target, data)
            local _, c = sprayerCover(target)
            return c ~= nil and not c.isConnected
        end,
    })
end
