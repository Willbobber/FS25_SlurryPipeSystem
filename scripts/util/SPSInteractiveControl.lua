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

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.2] Which SPS functions does a vehicle's own Interactive Control config carry?
--   has(vehicle, name, couplingId)   the same answer on every machine (the vehicle's XML only) - game rules use this
--   owns(vehicle, name, couplingId)  has() + Interactive Control is usable by THIS player (their IC setting is not
--                                    "off") - the SPS key / prompt for that control is hidden then (William
--                                    2026-12-13: "any IC button that has a menu key, that key should be hidden")
--   ownsAny(vehicle, name, ...)      owns() on any vehicle of the attached combination (a cab button on the tractor)
-- couplingId = the #spsCoupling of the <function> (SPS_COUPLER_CLAMP / SPS_COUPLER_VALVE / SPS_LIQUID_VALVE); nil = any.
-- Read from IC's loaded controllers (spec_interactiveControl.interactiveControllers[].interactiveActors[] with
-- .data.name + .loadData - FS25_interactiveControl InteractiveController.lua / InteractiveActorFunction.lua).
-- ---------------------------------------------------------------------------
function SPSInteractiveControl.isLoaded()
    return g_modIsLoaded ~= nil and g_modIsLoaded[SPSInteractiveControl.MOD_NAME] == true
end

local function functionMap(vehicle)
    -- [SPS 1.0.2.3] a placeable's controllers are in .spsICPlaceable (SPSInteractiveControlPlaceable.lua)
    local spec = vehicle ~= nil and (vehicle.spec_interactiveControl or vehicle.spsICPlaceable) or nil
    if spec == nil or spec.interactiveControllers == nil then return nil end
    local map = vehicle._spsICMap
    if map ~= nil and vehicle._spsICMapCount == #spec.interactiveControllers then return map end
    map = {}
    for _, controller in ipairs(spec.interactiveControllers) do
        if controller.enabled ~= false then
            for _, actor in ipairs(controller.interactiveActors or {}) do
                local name = actor.data ~= nil and actor.data.name or nil
                if name ~= nil and string.sub(name, 1, 4) == "SPS_" then
                    local m = map[name]
                    if m == nil then m = {}; map[name] = m end
                    local id = actor.loadData ~= nil and actor.loadData.spsCoupling or nil
                    if id ~= nil then m[id] = true end
                end
            end
        end
    end
    if spsInfo ~= nil then
        local names = {}
        for name, ids in pairs(map) do
            local list = {}
            for id in pairs(ids) do table.insert(list, tostring(id)) end
            table.insert(names, name .. (#list > 0 and ("[" .. table.concat(list, ",") .. "]") or ""))
        end
        spsInfo(string.format("[SPS IC] %s: %d controller(s), SPS functions: %s", tostring(vehicle.configFileName),
            #spec.interactiveControllers, #names > 0 and table.concat(names, " ") or "none"))
    end
    vehicle._spsICMap, vehicle._spsICMapCount = map, #spec.interactiveControllers
    return map
end

function SPSInteractiveControl.has(vehicle, name, couplingId)
    if not SPSInteractiveControl.isLoaded() then return false end
    local map = functionMap(vehicle)
    local m = map ~= nil and map[name] or nil
    if m == nil then return false end
    return couplingId == nil or m[couplingId] == true
end

-- this player's Interactive Control setting is not "off" (InteractiveControlManager.SETTING_STATE_OFF)
function SPSInteractiveControl.localUsable()
    if not SPSInteractiveControl.isLoaded() then return false end
    local ic = g_currentMission ~= nil and g_currentMission.interactiveControl or nil
    if ic == nil or ic.settings == nil or ic.settings.getSetting == nil then return true end
    local env = _G[SPSInteractiveControl.MOD_NAME]
    local off = env ~= nil and env.InteractiveControlManager ~= nil and env.InteractiveControlManager.SETTING_STATE_OFF or 3
    return ic.settings:getSetting("IC_STATE") ~= off
end

function SPSInteractiveControl.owns(vehicle, name, couplingId)
    return SPSInteractiveControl.has(vehicle, name, couplingId) and SPSInteractiveControl.localUsable()
end

function SPSInteractiveControl.ownsAny(vehicle, name, couplingId)
    if vehicle == nil or not SPSInteractiveControl.isLoaded() or not SPSInteractiveControl.localUsable() then return false end
    for _, v in ipairs(combination(vehicle)) do
        if SPSInteractiveControl.has(v, name, couplingId) then return true end
    end
    return false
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
            if M():vehicleHasSpreader(v) or M():isVehicleSelfPowered(v) then return stateFlag("pumpRunning")(v) end
            return v.getIsTurnedOn ~= nil and v:getIsTurnedOn() or false
        end,
        function(v)
            -- [SPS 1.0.2.2] 2026-12-13 self-powered tanker (Kotte TSA SPS rear panel): the panel's own pump handler
            -- (also when it has a spreader: togglePump's spreader branch calls setIsTurnedOn, which the TSA does not
            -- have - log 23:26:42 "attempt to call missing method 'setIsTurnedOn'")
            if M():isVehicleSelfPowered(v) and M().onSelfPumpToggle ~= nil then
                M():onSelfPumpToggle(v)
            else
                M():togglePump(v)
            end
        end)

    -- [SPS 1.0.2.2] SPS_REAR_VALVE (Kotte TSA SPS hydraulic lever, William 2026-12-13): the valve of a tanker's rear
    -- panel (<pumpControls>), on = open. The panel's own handler (state + event + its rear-controlled couplers).
    local function rearPanel(v)
        local e = M():getVehicleEntry(v)
        return e ~= nil and e.pumpControlActivatables ~= nil and e.pumpControlActivatables[1] or nil
    end
    addToggle("SPS_REAR_VALVE",
        function(v) return rearPanel(v) ~= nil end,
        stateFlag("valveOpen"),
        function(v) rearPanel(v):_onValve() end)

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
            -- [SPS 1.0.2.2] 2026-12-13 slurry tankers too (Kotte TSA SPS spout): the same activatables on the vehicle entry
            local vEntry = M().getVehicleEntry ~= nil and M():getVehicleEntry(v) or nil
            for _, aca in ipairs(vEntry ~= nil and vEntry.animationControlActivatables or {}) do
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

    -- [SPS 1.0.2.2] Coupler click points on the machine itself (Kaweco Profi II SPS, William 2026-12-13). Pipe mode
    -- only - with original pipes the keys do it all and these are blocked. Which coupler: #spsCoupling on the
    -- <function> = the id of the <pipeCoupling> / <liquidPipeCoupling> (default 1).
    --   SPS_COUPLER_CLAMP   on = clamp shut   (SPSM_PhysPipes hand clamp; several click points may share it)
    --   SPS_COUPLER_VALVE   on = valve open   (the coupler's own manual valve, same as hold R at the coupler)
    --   SPS_LIQUID_VALVE    on = valve open   (80 mm water / milk fitting's ball valve, same as R at the fitting)
    local function loadCoupling(xmlFile, key, data)
        data.spsCoupling = tonumber(xmlFile:getString(key .. "#spsCoupling")) or 1
        -- [SPS 1.0.2.3] SPS_LIQUID_VALVE on a barn: its milk and water fittings are both id 1 - spsLane="MILK" / "WATER"
        local lane = xmlFile:getString(key .. "#spsLane")
        data.spsLane = lane ~= nil and string.upper(lane) or nil
        return true
    end
    local function pipeMode()
        return M() ~= nil and M().physicalPipesEnabled == true
    end

    -- [SPS 1.0.2.2] SPS_PIPE_HANGERS spsAnimation="hangers01": one row of pipe hangers on a rack (Kotte FRC 65 SPS,
    -- William 2026-12-13). on = swung out. A row with a pipe on it does not fold in; a folded row takes no pipe
    -- (SPSM_PhysPipes physSlotHangerOut). The animation is the vehicle's own - AnimatedVehicle syncs it.
    local function hangerOut(v, anim)
        if v.getAnimationTime == nil then return false end
        if v.getIsAnimationPlaying ~= nil and v:getIsAnimationPlaying(anim) and v.getAnimationSpeed ~= nil then
            return (v:getAnimationSpeed(anim) or 0) > 0
        end
        return (v:getAnimationTime(anim) or 0) >= 0.5
    end
    local function setHangers(target, data, want, noEventSend)
        if noEventSend or M() == nil then return end
        local anim = data ~= nil and data.spsCoupling or nil
        if anim == nil or target.playAnimation == nil or target.getAnimationExists == nil or not target:getAnimationExists(anim) then return end
        if hangerOut(target, anim) == want then return end
        if not want and M().physHangerRowHasPipe ~= nil and M():physHangerRowHasPipe(target, anim) then
            if g_currentMission ~= nil then g_currentMission:showBlinkingWarning(g_i18n:getText("warning_spsHangersHoldPipe"), 2500) end
            return
        end
        target:playAnimation(anim, want and 1 or -1, nil, false)
    end
    add("SPS_PIPE_HANGERS", {
        posFunc = function(target, data, noEventSend) setHangers(target, data, true,  noEventSend) end,
        negFunc = function(target, data, noEventSend) setHangers(target, data, false, noEventSend) end,
        updateFunc = function(target, data)
            local anim = data ~= nil and data.spsCoupling or nil
            if anim == nil or target.getAnimationExists == nil or not target:getAnimationExists(anim) then return nil end
            return hangerOut(target, anim)
        end,
        isBlockedFunc = function(target, data)
            local anim = data ~= nil and data.spsCoupling or nil
            return pipeMode() and anim ~= nil and target.getAnimationExists ~= nil and target:getAnimationExists(anim)
        end,
        -- kept under spsCoupling so SPSInteractiveControl.has(vehicle, "SPS_PIPE_HANGERS", "hangers01") answers per row
        loadFunc = function(xmlFile, key, data)
            data.spsCoupling = xmlFile:getString(key .. "#spsAnimation")
            return data.spsCoupling ~= nil
        end,
    })
    -- finder(v, id) -> coupling;  isOn(c);  set(v, c, want);  usable(v, c)
    local function addCoupler(name, finder, isOn, set, usable)
        local function find(target, data)
            if M() == nil then return nil, nil end
            local id = data ~= nil and data.spsCoupling or 1
            for _, v in ipairs(combination(target)) do
                local c = finder(v, id, data)
                if c ~= nil then return v, c end
            end
            return nil, nil
        end
        local function apply(target, data, want, noEventSend)
            if noEventSend or not pipeMode() then return end
            local v, c = find(target, data)
            if v == nil or isAI(v) or (usable ~= nil and not usable(v, c)) then return end
            if isOn(c) ~= want then set(v, c, want) end
        end
        add(name, {
            posFunc = function(target, data, noEventSend) apply(target, data, true,  noEventSend) end,
            negFunc = function(target, data, noEventSend) apply(target, data, false, noEventSend) end,
            updateFunc = function(target, data)
                local v, c = find(target, data)
                if v == nil then return nil end
                return isOn(c)
            end,
            isBlockedFunc = function(target, data)
                if not pipeMode() then return false end
                local v, c = find(target, data)
                return v ~= nil and not isAI(v) and (usable == nil or usable(v, c))
            end,
            loadFunc = loadCoupling,
        })
    end
    local function slurryCoupling(v, id)
        -- [SPS 1.0.2.3] ...or a placeable's own coupler (store coupling), for a click point on a barn / store
        return M():_findCouplingById(v, id, false) or M():_findCouplingById(v, id, true)
    end
    addCoupler("SPS_COUPLER_CLAMP", slurryCoupling,
        function(c) return c.clampClosed == true end,
        function(v, c, want) M():couplerClampRequest(v, c, want) end,
        function(v, c) return M():physClampManual(c) end)
    addCoupler("SPS_COUPLER_VALVE", slurryCoupling,
        function(c) return c.valveOpen == true end,
        function(v, c, want)
            -- a placeable's coupler: no vehicle, as its own R prompt does (SPSPipeActivatable.new(nil, sc))
            local owner = c.placeable == nil and v or nil
            if want then M():onValveOpen(owner, c) else M():onValveClose(owner, c) end
        end,
        function(v, c) return M():couplingHasOwnValve(c) and not c.valveFromRearControl end)
    addCoupler("SPS_LIQUID_VALVE",
        function(v, id, data)
            local lane = data ~= nil and data.spsLane or nil
            local pEntry = lane ~= nil and M().getLiquidLanePlaceableEntry ~= nil and M():getLiquidLanePlaceableEntry(v) or nil
            if pEntry ~= nil then
                for _, c in ipairs(pEntry.couplings) do
                    if c.id == id and c.lane ~= nil and c.lane.key == lane then return c end
                end
                return nil
            end
            return M()._findLiquidLaneCouplingById ~= nil and M():_findLiquidLaneCouplingById(v, id) or nil
        end,
        function(c) return c.ballValveOpen == true end,
        function(v, c, want) M():onLaneFittingValveToggle(c) end,
        function(v, c) return c.hasValve ~= false end)
    -- [SPS 1.0.2.3] SPS_SILO_VALVE  on = valve open  (fert / herb silo coupler's hand valve, same as R at the coupler:
    -- only with a pipe on it - SPSM_SiloFill siloValveShown). William 2026-12-21.
    addCoupler("SPS_SILO_VALVE",
        function(v, id)
            if M().handValveFindCoupling == nil then return nil end
            local _, sc = M():handValveFindCoupling(v, id)   -- a store's coupler, or a sprayer vehicle's own fitting
            return sc
        end,
        function(c) return c.ballValveOpen == true end,
        function(v, c, want) if SPSSiloValveEvent ~= nil then SPSSiloValveEvent.sendRequest(v, c.id, want) end end,
        function(v, c) return M():siloValveShown(c) end)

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

    -- [SPS 1.0.2.2] SPS_SPRAYER_IBC (William 2026-12-13, a button next to the coupler): what R at the sprayer's control
    -- spot does. on = something is connected. Click with nothing connected: connect the tank in reach, or - none in
    -- reach - drop an empty IBC in front of the coupler and connect it ("Hold: add IBC"). Click while connected:
    -- disconnect. The key's own handlers, with all their checks (door open, sprayer not empty for an IBC).
    local function sprayerCtl(entry)
        local pc = entry.pumpControls ~= nil and entry.pumpControls[1] or nil
        return pc ~= nil and pc.activatable or nil
    end
    addSprayer("SPS_SPRAYER_IBC",
        function(v, entry) return pipeOn(entry) end,
        function(v, entry, want)
            local ctl = sprayerCtl(entry)
            if ctl == nil then return end
            local c = ctl:_getCoupling()
            if c == nil then return end
            if pipeMode() then
                -- bought pipes: the button only drops an IBC (SPSM_IBC leaves it unconnected); pipes go on by hand
                if not c.isConnected then ctl:_onLongHold() end
            elseif c.isConnected or M():findOverlappingSprayerCoupler(c) ~= nil then
                ctl:_onActivate()
            else
                ctl:_onLongHold()
            end
        end,
        function(v, entry)
            if sprayerCtl(entry) == nil then return false end
            return not (pipeMode() and pipeOn(entry))   -- pipe mode + connected: nothing for the button to do
        end)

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
