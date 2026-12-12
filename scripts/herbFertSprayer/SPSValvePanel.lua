-- ============================================================================
-- SPSValvePanel.lua  -  [SPS 2026-12-12] a sprayer's valve panel (William's Hardi Mega 1200L)
-- ============================================================================
-- The machine carries a panel of valve levers and push buttons and a decal chart that says which of them must be
-- where for each job. This file holds that chart as data and works in one of two ways:
--
--   AUTO   (Interactive Control not installed): the levers move by themselves to the chart position of whatever the
--          sprayer is doing - nothing is ever blocked, the sprayer is driven by the normal SPS controls.
--   MANUAL (FS25_interactiveControl installed and the vehicle XML gives the levers click points): the player sets the
--          levers; SPS only does a job when the levers match the chart, otherwise it stops / refuses with a warning
--          that names the lever. AI helpers ignore the panel.
--   The two are worked out PER LEVER: a lever Interactive Control drives is MANUAL, every other lever is AUTO. The
--   Hardi Mega 1200L has Interactive Control on lever 4 (front tank) only - the rest follow the settings.
--
-- XML (inside <sprayerPipeSystem>):
--     <valvePanel>
--         <switch animation="spsSwitch01" label="lever 1 (top left)" positions="SPRAY=0 OFF=0.5 OUT=1" rest="OFF"/>
--         <job name="SPRAY" needs="spsSwitch06=MAIN_TANK spsSwitch01=SPRAY"/>
--     </valvePanel>
--   switch  animation = a vehicle animation whose TIME (0..1) is the lever position; positions = named times; rest =
--           the position it takes when no job needs it (AUTO) and on a machine that was never saved (MANUAL);
--           label = how warnings name it.
--   job     name = one of the states below; needs = "animation=POSITION" pairs that must hold for the job.
-- Job names:
--     SPRAY      spraying: the sprayer is turned on
--     FLOW       pipe on and the flow valve open (either direction)
--     CHEM       chemical poured in at the chem bowl (AUTO: while the bowl's cover is open)
--     FILL       pipe on, direction LOAD, into the main tank
--     RINSEFILL  pipe on, direction LOAD, into the rinse tank
--     EMPTY      pipe on, direction UNLOAD
--     WASHOUT    a washout cycle
--     FRONTTANK  a front tank working with this sprayer
--     LANCE      the hand lance: out of its holder, or - <handLance valveClick="true"> with Interactive Control - the
--                lance valve clicked on at the panel (SPS_SPRAYER_LANCE); the lance then only runs with that valve on
--     CANRINSE   AUTO only: the 5 s after a pour into the bowl
--
-- The lever positions are animation times, so in MANUAL they are saved and synced by Interactive Control itself and
-- every peer reads the same thing; in AUTO every peer derives them from state that is already synced. No SPS event.
--
-- Interactive Control facts used (FS25_interactiveControl 1.2.0.1, src/interactiveControl/InteractiveController.lua,
-- interactiveActors/InteractiveActorAnimation.lua): spec_interactiveControl.interactiveControllers[], each with
-- interactiveActors[] (the animation actor has .name), .loadedDirty (true = state came from the savegame) and
-- :setStateValue(value, updateStates, forced, noEventSend); an analog controller's state value IS the animation time.
--
-- Hand lance (same file, <handLance>): the lance itself is the game's pressure washer lance, a hand tool spawned by the
-- vehicle's own <handToolHolders> (take it, walk around on its tether, wash vehicles). This block ties it to the sprayer:
--     <handLance holderIndex="1" fillUnitIndex="2" litersPerSecond="0.25" hideNode="lance"/>
--   holderIndex      which <handToolHolder> of the vehicle
--   fillUnitIndex    the tank the lance draws from (rinse tank); empty = the lance will not run
--   litersPerSecond  water used while the trigger is held
--   hideNode         the vehicle's own lance mesh: shown while the lance is in its holder (the hand tool's model is
--                    hidden then), hidden while the lance is in a player's hands
-- ============================================================================

SPSValvePanel = {}
SPSValvePanel.IC_MOD_NAME = "FS25_interactiveControl"

local JOBS = { SPRAY = true, CHEM = true, FILL = true, RINSEFILL = true, EMPTY = true, WASHOUT = true,
               FRONTTANK = true, LANCE = true, CANRINSE = true, FLOW = true }
local POUR_MS, CANRINSE_MS = 1500, 5000
local WARN_MS = 1500

local function plog(fmt, ...)
    if SPSDebugConfig == nil or not SPSDebugConfig.isOn("SPSValvePanel") then return end
    print("[SPS PANEL] " .. string.format(fmt, ...))
end

local function pretty(name)
    return string.lower((string.gsub(name, "_", " ")))
end

-- <valvePanel> under the given sprayerPipeSystem key prefix; nil when the vehicle has none
function SPSValvePanel.readConfig(xmlFile, kp)
    local base = kp .. "valvePanel"
    if not xmlFile:hasProperty(base) then return nil end
    local panel = { switches = {}, byAnim = {}, jobs = {} }
    local i = 0
    while true do
        local key = string.format("%s.switch(%d)", base, i)
        if not xmlFile:hasProperty(key) then break end
        local anim = xmlFile:getString(key .. "#animation")
        if anim ~= nil then
            local sw = { anim = anim, label = xmlFile:getString(key .. "#label") or anim, positions = {}, rest = 0 }
            for name, value in string.gmatch(xmlFile:getString(key .. "#positions") or "", "(%S+)=([%d%.]+)") do
                table.insert(sw.positions, { name = string.upper(name), time = tonumber(value) or 0 })
            end
            local restName = string.upper(xmlFile:getString(key .. "#rest") or "")
            for _, pos in ipairs(sw.positions) do
                if pos.name == restName then sw.rest = pos.time end
            end
            table.insert(panel.switches, sw)
            panel.byAnim[anim] = sw
        end
        i = i + 1
    end
    i = 0
    while true do
        local key = string.format("%s.job(%d)", base, i)
        if not xmlFile:hasProperty(key) then break end
        local name = string.upper(xmlFile:getString(key .. "#name") or "")
        if not JOBS[name] then
            print(string.format("[SPS] WARNING: valvePanel job '%s' is not a known job name", name))
        else
            local needs = {}
            for anim, posName in string.gmatch(xmlFile:getString(key .. "#needs") or "", "(%S+)=(%S+)") do
                local sw, found = panel.byAnim[anim], nil
                for _, pos in ipairs(sw ~= nil and sw.positions or {}) do
                    if pos.name == string.upper(posName) then found = pos end
                end
                if found ~= nil then
                    table.insert(needs, { sw = sw, pos = found })
                else
                    print(string.format("[SPS] WARNING: valvePanel job '%s': '%s=%s' names no switch position", name, anim, posName))
                end
            end
            panel.jobs[name] = needs
        end
        i = i + 1
    end
    return panel
end

-- ---------------------------------------------------------------------------
-- mode
-- ---------------------------------------------------------------------------
-- the Interactive Control controller that drives a vehicle animation, nil when there is none
local function icController(vehicle, animName)
    local spec = vehicle.spec_interactiveControl
    if spec == nil or spec.interactiveControllers == nil then return nil end
    for _, controller in pairs(spec.interactiveControllers) do
        for _, actor in ipairs(controller.interactiveActors or {}) do
            if actor.name == animName then return controller end
        end
    end
    return nil
end

-- MANUAL when Interactive Control is loaded and drives at least one lever of this vehicle. Worked out once.
local function ensureMode(entry)
    local panel = entry.valvePanel
    if panel.manual ~= nil then return panel.manual end
    panel.manual = false
    local v = entry.object
    if g_modIsLoaded ~= nil and g_modIsLoaded[SPSValvePanel.IC_MOD_NAME] and v ~= nil then
        for _, sw in ipairs(panel.switches) do
            sw.controller = icController(v, sw.anim)
            if sw.controller ~= nil then panel.manual = true end
        end
    end
    plog("%s: panel mode %s", tostring(v and v.configFileName), panel.manual and "MANUAL (Interactive Control)" or "AUTO")
    return panel.manual
end

local function isAI(vehicle)
    local root = vehicle.getRootVehicle ~= nil and vehicle:getRootVehicle() or vehicle
    return root ~= nil and root.getIsAIActive ~= nil and root:getIsAIActive() == true
end

-- the named position a lever is nearest to right now
local function positionOf(vehicle, sw)
    local t = vehicle:getAnimationTime(sw.anim) or 0
    local best, bd = nil, math.huge
    for _, pos in ipairs(sw.positions) do
        local d = math.abs(pos.time - t)
        if d < bd then best, bd = pos, d end
    end
    return best
end

-- May the sprayer do this job with the levers as they are? AUTO / no panel / AI helper / job not on the chart = yes.
-- Returns ok, warning text.
function SPSValvePanel.check(entry, jobName)
    local panel = entry ~= nil and entry.valvePanel or nil
    local v = entry ~= nil and entry.object or nil
    if panel == nil or v == nil or v.getAnimationTime == nil then return true end
    if not ensureMode(entry) or isAI(v) then return true end
    for _, need in ipairs(panel.jobs[jobName] or {}) do
        if need.sw.controller ~= nil and positionOf(v, need.sw) ~= need.pos then
            return false, string.format("Valve panel: set %s to %s", need.sw.label, pretty(need.pos.name))
        end
    end
    return true
end

-- the same for a vehicle (any vehicle: no panel = yes)
function SPSValvePanel.allows(vehicle, jobName)
    local m = g_slurryPipeManager
    local entry = m ~= nil and m.getSprayerVehicleEntry ~= nil and m:getSprayerVehicleEntry(vehicle) or nil
    if entry == nil then return true end
    return SPSValvePanel.check(entry, jobName)
end

function SPSValvePanel.warn(text)
    if text ~= nil and g_currentMission ~= nil and g_currentMission.showBlinkingWarning ~= nil then
        g_currentMission:showBlinkingWarning(text, 3000)
    end
end

-- a warning for whoever is working this machine on this PC: sitting in its combination, or standing next to it
local function warnNear(panel, vehicle, text)
    local now = g_time or 0
    if panel.warnTime ~= nil and now - panel.warnTime < WARN_MS then return end
    local show = false
    local root = vehicle.getRootVehicle ~= nil and vehicle:getRootVehicle() or vehicle
    if root ~= nil and root.getIsEntered ~= nil and root:getIsEntered() then
        show = true
    elseif g_localPlayer ~= nil and g_localPlayer.rootNode ~= nil and entityExists(g_localPlayer.rootNode)
    and vehicle.rootNode ~= nil then
        local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
        local vx, vy, vz = getWorldTranslation(vehicle.rootNode)
        show = MathUtil.vector3Length(px - vx, py - vy, pz - vz) < 10
    end
    if show then
        panel.warnTime = now
        SPSValvePanel.warn(text)
    end
end

-- ---------------------------------------------------------------------------
-- what the sprayer is doing, as a set of job names
-- ---------------------------------------------------------------------------
local function currentStates(manager, entry, panel)
    local vehicle = entry.object
    local set = {}

    local connected = false
    for _, c in ipairs(entry.couplings or {}) do
        if c.isConnected then connected = true break end
    end
    set.connected = connected

    local washing = SPSChemWashout ~= nil and SPSChemWashout.isBusy(vehicle.spsChemMix)
    if washing then
        set.WASHOUT = true
    elseif connected then
        if entry.state ~= nil and entry.state.direction == SPS_SPRAYER_DIRECTION_FILL then
            if SPSChemWashout ~= nil and SPSChemWashout.isRinseTarget(vehicle) then
                set.RINSEFILL = true
            else
                set.FILL = true
            end
        else
            set.EMPTY = true
        end
    elseif entry.chemStation ~= nil and entry.chemStation.bowlAnim ~= nil
    and SPSChemStation ~= nil and SPSChemStation.bowlIsOut(entry) then
        set.CHEM = true
    elseif vehicle.getIsTurnedOn ~= nil and vehicle:getIsTurnedOn() then
        set.SPRAY = true
    end
    if connected and entry.state ~= nil and entry.state.valveOpen then set.FLOW = true end

    -- the 5 s after a pour that came through the bowl shape (SPSChemStation.install): the container is rinsed
    if entry._chemBowlHitTime ~= nil and SPSChemStation ~= nil and SPSChemStation.bowlIsOut(entry) then
        local since = (g_time or 0) - entry._chemBowlHitTime
        if since > POUR_MS and since <= POUR_MS + CANRINSE_MS then set.CANRINSE = true end
    end

    -- front tank: looked up about once a second (attach / detach is slow), on every peer
    local now = g_time or 0
    if panel.frontCheckTime == nil or now - panel.frontCheckTime > 1000 then
        panel.frontCheckTime = now
        panel.hasFront = false
        if vehicle.getRootVehicle ~= nil and manager._comboFindFrontForRear ~= nil then
            local root = vehicle:getRootVehicle()
            if root ~= nil and root ~= vehicle then
                panel.hasFront = manager:_comboFindFrontForRear(vehicle, root) ~= nil
            end
        end
    end
    if panel.hasFront then set.FRONTTANK = true end

    local lance = entry.handLance
    if lance ~= nil then
        if SPSValvePanel.lanceHasValve(entry) then
            if lance.valveOn then set.LANCE = true end
        elseif lance.taken then
            set.LANCE = true
        end
    end

    return set
end

-- AUTO: later jobs win where two jobs want the same lever
local AUTO_ORDER = { "SPRAY", "CHEM", "EMPTY", "FILL", "RINSEFILL", "FLOW", "LANCE", "WASHOUT", "FRONTTANK", "CANRINSE" }

local function updateAuto(entry, panel, set)
    local v = entry.object
    for _, sw in ipairs(panel.switches) do sw.want = sw.rest end
    for _, name in ipairs(AUTO_ORDER) do
        if set[name] then
            for _, need in ipairs(panel.jobs[name] or {}) do need.sw.want = need.pos.time end
        end
    end
    for _, sw in ipairs(panel.switches) do
        -- a lever Interactive Control drives is the player's: never moved from here
        if sw.controller == nil and sw.target ~= sw.want then
            if not v:getAnimationExists(sw.anim) then
                if not sw.warned then
                    sw.warned = true
                    print(string.format("[SPS] WARNING: valvePanel animation '%s' not found in the animations of %s",
                        tostring(sw.anim), tostring(v.configFileName)))
                end
            elseif sw.target == nil then
                v:setAnimationTime(sw.anim, sw.want, true)       -- first frame: snap, no movement
            else
                local cur = v:getAnimationTime(sw.anim) or 0
                v:setAnimationStopTime(sw.anim, sw.want)
                v:playAnimation(sw.anim, sw.want > cur and 1 or -1, cur, true)
                plog("%s: %s -> %.2f", tostring(v.configFileName), sw.anim, sw.want)
            end
            sw.target = sw.want
        end
    end
end

local function updateManual(manager, entry, panel, set)
    local v = entry.object

    -- a machine that was never saved with Interactive Control: put the levers in their rest positions (server, once)
    if not panel.icInit then
        panel.icInit = true
        if g_server ~= nil then
            for _, sw in ipairs(panel.switches) do
                local c = sw.controller
                if c ~= nil and not c.loadedDirty and c.setStateValue ~= nil
                and math.abs((c.stateValue or 0) - sw.rest) > 0.01 then
                    c:setStateValue(sw.rest, true, true)
                    plog("%s: %s set to its rest position %.2f", tostring(v.configFileName), sw.anim, sw.rest)
                end
            end
        end
    end

    -- spraying with the levers wrong: turned off again
    if not set.WASHOUT and v.getIsTurnedOn ~= nil and v:getIsTurnedOn() then
        local ok, text = SPSValvePanel.check(entry, "SPRAY")
        if not ok then
            if v.isServer and v.setIsTurnedOn ~= nil then v:setIsTurnedOn(false) end
            warnNear(panel, v, text)
            plog("%s: spraying stopped - %s", tostring(v.configFileName), tostring(text))
        end
    end

    -- pipe flow with the levers wrong: valve shut again
    if set.connected and entry.state ~= nil and entry.state.valveOpen then
        local job = (set.FILL and "FILL") or (set.RINSEFILL and "RINSEFILL") or (set.EMPTY and "EMPTY") or nil
        if job ~= nil then
            local ok, text = SPSValvePanel.check(entry, job)
            if not ok then
                if g_server ~= nil then manager:onSprayerToggleValve(v) end
                warnNear(panel, v, text)
                plog("%s: %s stopped - %s", tostring(v.configFileName), job, tostring(text))
            end
        end
    end
end

-- called every frame for a sprayer entry with a panel (SlurryPipeManager:update)
function SPSValvePanel.update(manager, entry)
    local panel = entry.valvePanel
    local v = entry.object
    if panel == nil or v == nil or v.getAnimationExists == nil then return end
    local set = currentStates(manager, entry, panel)
    -- [SPS 2026-12-12] per lever, not per machine: a lever with an Interactive Control controller is set by the player
    -- and gates the jobs that need it (updateManual / check), every other lever follows the state (updateAuto)
    local manual = ensureMode(entry)
    updateAuto(entry, panel, set)
    if manual then updateManual(manager, entry, panel, set) end
end

-- ============================================================================
-- Hand lance
-- ============================================================================
function SPSValvePanel.readLance(xmlFile, kp, findNode)
    local key = kp .. "handLance"
    if not xmlFile:hasProperty(key) then return nil end
    return {
        holderIndex = xmlFile:getInt(key .. "#holderIndex", 1),
        fui         = xmlFile:getInt(key .. "#fillUnitIndex", 2),
        lps         = xmlFile:getFloat(key .. "#litersPerSecond", 0.25),
        hideNode    = findNode(xmlFile:getString(key .. "#hideNode")),
        valveClick  = xmlFile:getBool(key .. "#valveClick", false),
    }
end

-- the lance has its own valve at the panel: <handLance valveClick="true"> and Interactive Control on this vehicle
-- (the click point is the only way to turn it; without Interactive Control the lance just works)
function SPSValvePanel.lanceHasValve(entry)
    local lance, v = entry.handLance, entry.object
    return lance ~= nil and lance.valveClick == true and v ~= nil and v.spec_interactiveControl ~= nil
        and g_modIsLoaded ~= nil and g_modIsLoaded[SPSValvePanel.IC_MOD_NAME] == true
end

-- every frame, every peer (SlurryPipeManager:update)
function SPSValvePanel.updateLance(manager, entry, dt)
    local lance, v = entry.handLance, entry.object
    if lance == nil or v == nil then return end
    local spec = v.spec_handToolHolders
    local holder = spec ~= nil and spec.handToolHolders ~= nil and spec.handToolHolders[lance.holderIndex] or nil
    local tool = holder ~= nil and holder:getSpawnedHandTool() or nil
    if tool == nil then return end   -- still loading

    -- in the holder / in somebody's hands
    local taken = holder.handTool == nil
    if lance.taken ~= taken then
        lance.taken = taken
        if lance.hideNode ~= nil and entityExists(lance.hideNode) then setVisibility(lance.hideNode, not taken) end
        if tool.graphicalNode ~= nil and entityExists(tool.graphicalNode) then setVisibility(tool.graphicalNode, taken) end
        plog("%s: lance %s", tostring(v.configFileName), taken and "taken" or "in its holder")
    end

    -- spraying: needs water in the tank it draws from
    local ls = tool.spec_highPressureWasherLance
    if not taken or ls == nil or not ls.isActivated then return end
    local player = tool.getCarryingPlayer ~= nil and tool:getCarryingPlayer() or nil
    if SPSValvePanel.lanceHasValve(entry) and not lance.valveOn then
        tool:setIsActivated(false)
        if player ~= nil and player.isOwner then SPSValvePanel.warn("Turn the lance valve on at the valve panel") end
        return
    end
    local lvl = v.getFillUnitFillLevel ~= nil and (v:getFillUnitFillLevel(lance.fui) or 0) or 0
    if lvl <= 0.001 then
        tool:setIsActivated(false)
        if player ~= nil and player.isOwner and g_currentMission ~= nil then
            local key = "warning_spsLanceNoWater"
            g_currentMission:showBlinkingWarning(g_i18n:hasText(key) and g_i18n:getText(key) or "The rinse tank is empty", 2000)
        end
        return
    end
    if g_server ~= nil then
        local amount = math.min(lance.lps * dt * 0.001, lvl)
        if amount > 0 then
            manager:removeFromSource({ type = "FILL_UNIT_ONLY", vehicle = v, fillUnitIndex = lance.fui }, amount,
                v:getFillUnitFillType(lance.fui), v)
        end
    end
end
