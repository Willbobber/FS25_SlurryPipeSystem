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
--   SPS_TOGGLE_ANIMATION_CONTROL  sprayer chem bowl / lid   SPSAnimationControlActivatable:_onToggle (sprayer <animationControl>)
--   SPS_SPRAYER_FLOW / _DIRECTION / _FILL_TANK / _WASHOUT / _LANCE / _MIX_CALC   sprayer valve panel click points (end of file)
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

    -- [SPS 2026-12-12] sprayer <animationControl> (chem bowl / chem bowl lid, Hardi Mega 1200L): on = moved out / open.
    -- The control the sprayer's walk-up pump control drives with the SPS animation key
    -- (SPSSprayerPumpControl:_stationAnimControl -> SPSAnimationControlActivatable:_onToggle, with its own gates).
    local function stationControl(target)
        if M() == nil or M().getSprayerVehicleEntry == nil then return nil end
        for _, v in ipairs(combination(target)) do
            local entry = M():getSprayerVehicleEntry(v)
            -- every animation control of the sprayer is in entry.animationControlActivatables (SPSM_Sprayers), whether
            -- it shares a pump control's prompt or stands alone
            for _, aca in ipairs(entry ~= nil and entry.animationControlActivatables or {}) do
                if aca:_hasAnimation() then return aca end
            end
        end
        return nil
    end
    local function setStation(target, want, noEventSend)
        if noEventSend then return end
        local aca = stationControl(target)
        if aca ~= nil and aca:_isOut() ~= want then aca:_onToggle() end
    end
    add("SPS_TOGGLE_ANIMATION_CONTROL", {
        posFunc = function(target, data, noEventSend) setStation(target, true,  noEventSend) end,
        negFunc = function(target, data, noEventSend) setStation(target, false, noEventSend) end,
        updateFunc = function(target, data)
            local aca = stationControl(target)
            if aca == nil then return nil end
            return aca:_isOut()
        end,
        isBlockedFunc = function(target, data)
            return stationControl(target) ~= nil
        end,
    })

    -- [SPS 2026-12-12] Sprayer valve panel click points (Hardi Mega 1200L, William: one click point per setting, the
    -- levers follow by themselves - SPSValvePanel). Each does what the key at the sprayer's control spot does.
    -- The sprayer of the combination + its entry (a water / milk trailer's lane bridge is not a sprayer).
    local function sprayerFor(target)
        if M() == nil or M().getSprayerVehicleEntry == nil then return nil, nil end
        for _, v in ipairs(combination(target)) do
            local entry = M():getSprayerVehicleEntry(v)
            if entry ~= nil and entry.state ~= nil and not entry.isLiquidLaneBridge then return v, entry end
        end
        return nil, nil
    end
    local function pipeOn(entry)
        for _, c in ipairs(entry.couplings or {}) do
            if c.isConnected then return true end
        end
        return false
    end
    -- isOn(v, entry) reads the state, set(v, entry, want) changes it (called only when it differs), usable(v, entry)
    local function addSprayer(name, isOn, set, usable)
        local function apply(target, want, noEventSend)
            if noEventSend then return end
            local v, entry = sprayerFor(target)
            if v == nil or isAI(v) or (usable ~= nil and not usable(v, entry)) then return end
            if isOn(v, entry) ~= want then set(v, entry, want) end
        end
        add(name, {
            posFunc = function(target, data, noEventSend) apply(target, true,  noEventSend) end,
            negFunc = function(target, data, noEventSend) apply(target, false, noEventSend) end,
            updateFunc = function(target, data)
                local v, entry = sprayerFor(target)
                if v == nil then return nil end
                return isOn(v, entry)
            end,
            isBlockedFunc = function(target, data)
                local v, entry = sprayerFor(target)
                return v ~= nil and not isAI(v) and (usable == nil or usable(v, entry))
            end,
        })
    end

    -- flow valve: on = open. Pipe connected (the key is only offered then). Same handler as the key.
    addSprayer("SPS_SPRAYER_FLOW",
        function(v, entry) return entry.state.valveOpen == true end,
        function(v, entry)
            local pc = entry.pumpControls ~= nil and entry.pumpControls[1] or nil
            if pc ~= nil and pc.activatable ~= nil and pc.activatable._onFlow ~= nil then
                pc.activatable:_onFlow()
            else
                M():onSprayerToggleValve(v)
            end
        end,
        function(v, entry) return pipeOn(entry) end)

    -- direction: on = empty (unload), off = fill. Only with the flow valve shut. The key steps main tank -> wash tank
    -- -> empty; here the tank is its own click point (SPS_SPRAYER_FILL_TANK), so this one only swaps fill / empty.
    addSprayer("SPS_SPRAYER_DIRECTION",
        function(v, entry) return entry.state.direction ~= SPS_SPRAYER_DIRECTION_FILL end,
        function(v, entry, want)
            local newDir = want and SPS_SPRAYER_DIRECTION_DISCHARGE or SPS_SPRAYER_DIRECTION_FILL
            entry.state.direction = newDir                      -- as SlurryPipeManager:onSprayerToggleDirection
            SPSSprayerDirectionEvent.sendEvent(v, newDir)
        end,
        function(v, entry) return pipeOn(entry) and not entry.state.valveOpen end)

    -- tank to fill: on = wash (rinse) tank, off = main tank. Sprayers with a rinse tank, flow valve shut.
    addSprayer("SPS_SPRAYER_FILL_TANK",
        function(v) return SPSChemWashout ~= nil and SPSChemWashout.isRinseTarget(v) end,
        function(v, entry, want) SPSChemWashout.request(v, SPSChemWashout.ACT_TARGET, want) end,
        function(v, entry)
            return SPSChemWashout ~= nil and SPSChemWashout.hasRinseTank(v) and not entry.state.valveOpen
        end)

    -- washout: on = a washout is running. Chem Mixing on (as the key). The key's handler with all its checks.
    addSprayer("SPS_SPRAYER_WASHOUT",
        function(v) return SPSChemWashout ~= nil and SPSChemWashout.isBusy(v.spsChemMix) == true end,
        function(v) SPSChemWashout.actionEventWashout(v) end,
        function(v)
            return SPSChemMix ~= nil and SPSChemMix.isOn() and SPSChemWashout ~= nil
                and SPSChemMix.isChemSprayer ~= nil and SPSChemMix.isChemSprayer(v)
        end)

    -- hand lance valve (<handLance valveClick="true">): on = valve open, the lance may run and the lever shows it
    -- (SPSValvePanel). The state lives on this PC's entry; Interactive Control replays the click on the other
    -- machines (noEventSend = true), so it is applied there too.
    local function setLance(target, want)
        local v, entry = sprayerFor(target)
        if entry ~= nil and entry.handLance ~= nil then entry.handLance.valveOn = want end
    end
    add("SPS_SPRAYER_LANCE", {
        posFunc = function(target, data, noEventSend) setLance(target, true)  end,
        negFunc = function(target, data, noEventSend) setLance(target, false) end,
        updateFunc = function(target, data)
            local v, entry = sprayerFor(target)
            if entry == nil or entry.handLance == nil then return nil end
            return entry.handLance.valveOn == true
        end,
        isBlockedFunc = function(target, data)
            local v, entry = sprayerFor(target)
            return entry ~= nil and entry.handLance ~= nil
        end,
    })

    -- mix calculator popup: no state, every click opens it (on the PC that clicked). Chem Mixing on (as the key).
    local function mixCalc(target, data, noEventSend)
        if noEventSend or SPSMixDialog == nil then return end
        local v = sprayerFor(target)
        if v ~= nil and SPSChemMix ~= nil and SPSChemMix.isOn() then SPSMixDialog.show(v) end
    end
    add("SPS_SPRAYER_MIX_CALC", {
        posFunc = mixCalc,
        negFunc = mixCalc,
        isBlockedFunc = function(target, data)
            return sprayerFor(target) ~= nil and SPSMixDialog ~= nil and SPSChemMix ~= nil and SPSChemMix.isOn()
        end,
    })
end
