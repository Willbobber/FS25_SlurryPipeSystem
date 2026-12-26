-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
--
-- SPSInteractiveControlPlaceable.lua  [SPS 1.0.2.3]
--
-- Interactive Control (FS25_interactiveControl, VertexDezign) click points on PLACEABLES.
-- Interactive Control 1.2.0.1 ships a vehicle specialization only: its controller / click point classes already accept
-- a placeable as target, but nothing loads or updates them for one. This file does that part from SPS, with IC's own
-- classes, at runtime - the IC mod is not changed. Without IC installed: nothing happens.
--
-- Placeable XML, the same layout as a vehicle's (only the root differs):
--   <placeable>
--     <interactiveControl>
--       <interactiveControls range="5">                      range = metres from a click point (default 5)
--   node = an i3dMapping id / index path as usual, OR the node's NAME (for nodes of an SPS nodeTree, which have no
--   mapping). A name that is there twice: "parentName/nodeName", e.g. "SPS_milkPipeCoupler01/IC_handle".
--         <interactiveControl posText="..." negText="...">
--           <function name="SPS_LIQUID_VALVE" spsCoupling="1"/>
--           <clickPoint node="IC_handle" size="0.04" type="OUTDOOR"/>
--         </interactiveControl>
--       </interactiveControls>
--     </interactiveControl>
--   </placeable>
-- Works: <clickPoint> / <button> type OUTDOOR, <function> (any IC function that makes sense without a vehicle - the SPS
-- ones look their coupling up on the placeable), <objectChange>, <dependingInteractiveControl>.
-- Not there (vehicle only in IC): <animation>, <outdoorTrigger> (the range above replaces it), configurations.
-- State: a <function> control follows SPS (its updateFunc), so it is right after loading / joining. A control with
-- only <objectChange> is NOT saved and not sent to a player who joins later.
--
-- What IC calls on its target that a placeable does not have (added to the placeable itself, only when missing):
--   loadSubSharedI3DFile                      InteractiveClickPoint:loadIconType (the click icon)
--   getInteractiveControllerByIndex           InteractiveActorDependingController
--   setInteractiveControllerStateValueByIndex ICStateValueEvent:run (IC's own multiplayer event)
--   setVehicleMaxUpdateTime                   InteractiveActorFunction:updateState
--   isInteractiveControlActivated             InteractiveAction:update (indoor branch only)

SPSICPlaceable = {}
SPSICPlaceable.BASE_KEY      = "placeable.interactiveControl"
SPSICPlaceable.DEFAULT_RANGE = 5
SPSICPlaceable.TEXT_DIRTY_MS = 1000   -- InteractiveControl.CONTROLLER_TEXT_DIRTY_TIME
SPSICPlaceable.entries       = {}

local TAG = "[SPS IC-P]"

local function dbg(fmt, ...)
    if SPSDebugConfig ~= nil and SPSDebugConfig.isOn("SPSInteractiveControlPlaceable") then
        print(TAG .. " " .. string.format(fmt, ...))
    end
end

local function icEnv()
    if SPSInteractiveControl == nil or not SPSInteractiveControl.isLoaded() then return nil end
    return _G[SPSInteractiveControl.MOD_NAME]
end

local function icManager()
    return g_currentMission ~= nil and g_currentMission.interactiveControl or nil
end

-- ---------------------------------------------------------------------------
-- Schema: IC's own path registrations, on the placeable schema. SPSMod:loadMap, before any placeable loads.
-- ---------------------------------------------------------------------------
function SPSICPlaceable.registerSchema()
    if SPSICPlaceable.schemaDone then return end
    local env = icEnv()
    if env == nil or Placeable == nil or Placeable.xmlSchema == nil then return end
    if env.InteractiveController == nil or env.InteractiveActorFunction == nil then
        print(TAG .. " WARNING: Interactive Control is loaded but its controller classes were not found - no click points on placeables")
        return
    end
    local schema   = Placeable.xmlSchema
    local controls = SPSICPlaceable.BASE_KEY .. ".interactiveControls"
    local base     = controls .. ".interactiveControl(?)"
    schema:register(XMLValueType.FLOAT, controls .. "#range", "Metres from a click point at which the controls wake up", SPSICPlaceable.DEFAULT_RANGE)
    -- every actor / action IC marks as valid for a placeable (click point, button, object change, depending control)
    env.InteractiveController.registerXMLPaths(schema, base)
    -- <function> is marked vehicle-only in IC, so the line above leaves it out
    env.InteractiveActorFunction.registerXMLPaths(schema, base .. ".function(?)", base)
    SPSICPlaceable.schemaDone = true
    if spsInfo ~= nil then spsInfo(TAG .. " Interactive Control paths registered for placeables") end
end

-- ---------------------------------------------------------------------------
-- The functions IC calls on its target
-- ---------------------------------------------------------------------------
local function addTargetFunctions(placeable)
    if placeable.loadSubSharedI3DFile == nil then
        -- as Vehicle:loadSubSharedI3DFile, without the vehicle's loading tasks
        placeable.loadSubSharedI3DFile = function(p, filename, callOnCreate, addToPhysics, callback, callbackTarget, callbackArgs)
            local function onLoaded(target, i3dNode, failedReason, args)
                if p.isDeleted or p.spsICPlaceable == nil then
                    if i3dNode ~= nil and i3dNode ~= 0 then delete(i3dNode) end
                    i3dNode = 0
                end
                if callback ~= nil then callback(target, i3dNode, failedReason, args) end
            end
            return g_i3DManager:loadSharedI3DFileAsync(filename, callOnCreate, addToPhysics, onLoaded, callbackTarget, callbackArgs)
        end
    end
    if placeable.getInteractiveControllerByIndex == nil then
        placeable.getInteractiveControllerByIndex = function(p, index)
            local data = p.spsICPlaceable
            if data == nil or index == nil then return nil end
            return data.interactiveControllers[index]
        end
    end
    if placeable.setInteractiveControllerStateValueByIndex == nil then
        placeable.setInteractiveControllerStateValueByIndex = function(p, index, stateValue, updateStates, forced, noEventSend)
            local controller = p:getInteractiveControllerByIndex(index)
            if controller ~= nil then controller:setStateValue(stateValue, updateStates, forced, noEventSend) end
        end
    end
    if placeable.setVehicleMaxUpdateTime == nil then
        placeable.setVehicleMaxUpdateTime = function() end
    end
    if placeable.isInteractiveControlActivated == nil then
        placeable.isInteractiveControlActivated = function()
            return SPSInteractiveControl ~= nil and SPSInteractiveControl.localUsable()
        end
    end
end

-- ---------------------------------------------------------------------------
-- Nodes by name: IC reads its nodes through target.i3dMappings (I3DUtil.indexToObject looks the string up there
-- first). A node of an SPS nodeTree is linked in at runtime and has no mapping, so one is added under the string the
-- XML uses: "name" or "parent/name".
-- ---------------------------------------------------------------------------
local function findByName(node, name)
    if node == nil or node == 0 or not entityExists(node) then return nil end
    if getName(node) == name then return node end
    for i = 0, getNumOfChildren(node) - 1 do
        local found = findByName(getChildAt(node, i), name)
        if found ~= nil then return found end
    end
    return nil
end

local function mapNodeByName(placeable, raw)
    if raw == nil or raw == "" or placeable.i3dMappings == nil or placeable.i3dMappings[raw] ~= nil then return end
    if string.find(raw, ">", 1, true) ~= nil or string.match(raw, "^[%d|]+$") ~= nil then return end   -- an index path
    local parentName, childName = string.match(raw, "^(.-)/(.+)$")
    for _, comp in ipairs(placeable.components) do
        local node
        if parentName ~= nil then
            local parent = findByName(comp.node, parentName)
            node = parent ~= nil and findByName(parent, childName) or nil
        else
            node = findByName(comp.node, raw)
        end
        if node ~= nil then
            placeable.i3dMappings[raw] = { nodeId = node, rootNode = comp.node }
            return
        end
    end
end

local NODE_ATTRIBUTES = { { "clickPoint", "node" }, { "clickPoint", "linkNode" }, { "button", "refNode" } }

local function mapControlNodes(placeable, xmlFile, controlKey)
    for _, attr in ipairs(NODE_ATTRIBUTES) do
        local i = 0
        while true do
            local key = string.format("%s.%s(%d)", controlKey, attr[1], i)
            if not xmlFile:hasProperty(key) then break end
            mapNodeByName(placeable, xmlFile:getString(key .. "#" .. attr[2]))
            i = i + 1
        end
    end
end

-- ---------------------------------------------------------------------------
-- Load / delete (Placeable.finalizePlacement / Placeable.delete in init.lua)
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.3] Click points SPS adds by itself (William 2026-12-21: "each coupler that is the same as the one for
-- the cow shed", handles too). A fitting is recognised by what it is - the shapes of the SPS connector library under
-- its mount node - so every building gets them, also a base game / other mod's one that SPS only has a nodeTree for:
--   slurryPipeConnectors04Coupler > clampHandle01     SPS_COUPLER_CLAMP   (coupler with a clamp animation)
--   slurryPipeConnectors04Coupler > valveHandle01     SPS_COUPLER_VALVE   (coupler with its own manual valve)
--   waterHoseConnector01 > ballValve > handle         SPS_LIQUID_VALVE    (80 mm fitting with a valve)
--                                                     SPS_SILO_VALVE      (fert / herb silo coupler, manualValve)
-- The click node sits where William put it on the medium cow barn (IC_clampHandle / IC_valveHandle01 / IC_handle);
-- a node of that name already under the handle is used as it is. A control the placeable's own XML already has for
-- that fitting is left alone. waterHoseConnector02 / 03 carry the same ball valve; the plastic handle is
-- sprayerConnector > sprayerConnectorHandle (a lane fitting's valve handle on some tankers and barns).
-- ---------------------------------------------------------------------------
-- Positions: the IC_ nodes of i3d/connectors/connections.i3d (William checked / placed them 2026-12-21).
local AUTO = {
    clamp   = { node = "IC_clampHandle",   t = { -0.192281, 0.284094, 0.06896 },     r = { 15.452, 0, 0 } },
    valve   = { node = "IC_valveHandle01", t = { 0, 0.368066, 0.0437302 },           r = { 0, 0, 0 } },
    ball    = { node = "IC_handle",        t = { -0.19, 0, 0.042 },                  r = { 90, 0, 180 } },   -- metal ball valve handle
    plastic = { node = "IC_handle",        t = { 0.139806, 0.0428907, -0.00401874 }, r = { 0, 0, 0 } },      -- sprayerConnectorHandle
}
local BALL_CONNECTORS = { "waterHoseConnector01", "waterHoseConnector02", "waterHoseConnector03" }

-- the valve handle of an 80 mm fitting: handle node + where its click node goes. nil = not a library fitting
local function fittingHandle(mount)
    for _, name in ipairs(BALL_CONNECTORS) do
        local connector = findByName(mount, name)
        local ballValve = connector ~= nil and findByName(connector, "ballValve") or nil
        local handle    = ballValve ~= nil and findByName(ballValve, "handle") or nil
        if handle ~= nil then return handle, AUTO.ball end
    end
    local connector = findByName(mount, "sprayerConnector")
    local handle    = connector ~= nil and findByName(connector, "sprayerConnectorHandle") or nil
    if handle ~= nil then return handle, AUTO.plastic end
    return nil, nil
end

local function directChild(parent, name)
    for i = 0, getNumOfChildren(parent) - 1 do
        local child = getChildAt(parent, i)
        if getName(child) == name then return child end
    end
    return nil
end

local function hasControl(data, fn, id, lane)
    for _, controller in ipairs(data.interactiveControllers) do
        for _, actor in ipairs(controller.interactiveActors or {}) do
            local ld = actor.loadData
            if actor.data ~= nil and actor.data.name == fn and ld ~= nil and ld.spsCoupling == id
               and (lane == nil or ld.spsLane == nil or ld.spsLane == lane) then
                return true
            end
        end
    end
    return false
end

-- target = a placeable, or a vehicle (data.isVehicle). o = { fn, pos, neg, def, handle, id, lane }
local function addAutoControl(target, data, env, ic, o)
    if #data.interactiveControllers >= 127 then return false end
    local def  = o.def
    local node = directChild(o.handle, def.node)
    if node == nil then
        node = createTransformGroup(def.node)
        link(o.handle, node)
        setTranslation(node, def.t[1], def.t[2], def.t[3])
        setRotation(node, math.rad(def.r[1]), math.rad(def.r[2]), math.rad(def.r[3]))
    end
    local root = data.isVehicle and "vehicle" or "placeable"
    if data.autoXml == nil then
        data.autoXml = XMLFile.create("spsICAuto", tostring(target.configFileName) .. ".spsIC", root,
            data.isVehicle and Vehicle.xmlSchema or Placeable.xmlSchema)
        if data.autoXml == nil then return false end
        data.autoCount = 0
    end
    local xml = data.autoXml
    local key = string.format("%s.interactiveControl.interactiveControls.interactiveControl(%d)", root, data.autoCount)
    local mapId = string.format("spsICAuto%d", data.autoCount)
    data.autoCount = data.autoCount + 1
    target.i3dMappings = target.i3dMappings or {}
    target.i3dMappings[mapId] = { nodeId = node, rootNode = target.rootNode }
    xml:setString(key .. ".function(0)#name", o.fn)
    xml:setString(key .. ".function(0)#spsCoupling", tostring(o.id))
    if o.lane ~= nil then xml:setString(key .. ".function(0)#spsLane", o.lane) end
    xml:setString(key .. ".clickPoint(0)#node", mapId)
    xml:setString(key .. ".clickPoint(0)#size", "0.04")
    xml:setString(key .. ".clickPoint(0)#type", "OUTDOOR")
    local controller = env.InteractiveController.new(ic.modName, ic.modDirectory)
    if not controller:loadFromXML(xml, key, target, #data.interactiveControllers + 1) then
        controller:delete()
        return false
    end
    -- the texts are SPS's own (the target may be a base game one: its customEnvironment does not know them)
    controller.posText, controller.negText = g_i18n:getText(o.pos), g_i18n:getText(o.neg)
    controller.spsAuto = true
    table.insert(data.interactiveControllers, controller)
    return true
end

local function makeTry(target, data, env, ic, added, skipped)
    return function(o, label)
        if o.handle == nil then table.insert(skipped, label) return end
        if hasControl(data, o.fn, o.id, o.lane) then return end
        if addAutoControl(target, data, env, ic, o) then
            table.insert(added, label)
        else
            table.insert(skipped, label .. " (load failed)")
        end
    end
end

local function addAutoControls(placeable, data, env, ic)
    local mgr = g_slurryPipeManager
    if mgr == nil then return nil end
    local added, skipped = {}, {}
    local try = makeTry(placeable, data, env, ic, added, skipped)
    for _, pEntry in ipairs(mgr.registeredPlaceables or {}) do
        if pEntry.placeable == placeable then
            for _, c in ipairs(pEntry.storeCouplings or {}) do
                if c.mountNode ~= nil and entityExists(c.mountNode) then
                    local coupler = findByName(c.mountNode, "slurryPipeConnectors04Coupler")
                    if coupler == nil then
                        table.insert(skipped, string.format("coupler %s (not the cow barn coupler model)", tostring(c.id)))
                    else
                        if c.connectorAnim ~= nil then
                            try({ fn = "SPS_COUPLER_CLAMP", pos = "action_spsOpenClamp", neg = "action_spsCloseClamp", def = AUTO.clamp,
                                  handle = findByName(coupler, "clampHandle01"), id = c.id }, string.format("clamp %s", tostring(c.id)))
                        end
                        if mgr.couplingHasOwnValve ~= nil and mgr:couplingHasOwnValve(c) and not c.valveFromRearControl then
                            try({ fn = "SPS_COUPLER_VALVE", pos = "action_spsICValveClose", neg = "action_spsICValveOpen", def = AUTO.valve,
                                  handle = findByName(coupler, "valveHandle01"), id = c.id }, string.format("valve %s", tostring(c.id)))
                        end
                    end
                end
            end
        end
    end
    local lEntry = mgr.getLiquidLanePlaceableEntry ~= nil and mgr:getLiquidLanePlaceableEntry(placeable) or nil
    if lEntry ~= nil then
        for _, c in ipairs(lEntry.couplings or {}) do
            local laneKey = c.lane ~= nil and c.lane.key or nil
            local label = string.format("%s fitting %s", tostring(laneKey), tostring(c.id))
            if c.hasValve ~= false and c.mountNode ~= nil and entityExists(c.mountNode) then
                local handle, def = fittingHandle(c.mountNode)
                if handle == nil and hasControl(data, "SPS_LIQUID_VALVE", c.id, laneKey) then
                    -- its own XML has it already
                else
                    local milk = laneKey == "MILK"
                    try({ fn = "SPS_LIQUID_VALVE", def = def, handle = handle, id = c.id, lane = laneKey,
                          pos = milk and "action_spsICMilkValveClose" or "action_spsICWaterValveClose",
                          neg = milk and "action_spsICMilkValveOpen" or "action_spsICWaterValveOpen" },
                        label .. (handle == nil and " (no library valve handle)" or ""))
                end
            end
        end
    end
    -- the fert / herb silo kind: a sprayer coupling whose handle is its hand valve (manualValve, SPSM_SiloFill)
    local sEntry = mgr.getSprayerPlaceableEntry ~= nil and mgr:getSprayerPlaceableEntry(placeable) or nil
    if sEntry ~= nil and not sEntry.isSourceVehicle then
        for _, c in ipairs(sEntry.couplings or {}) do
            if c.mountNode ~= nil and entityExists(c.mountNode) then
                if c.manualValve then
                    local handle, def = fittingHandle(c.mountNode)
                    try({ fn = "SPS_SILO_VALVE", pos = "action_spsICValveClose", neg = "action_spsICValveOpen", def = def,
                          handle = handle, id = c.id },
                        string.format("silo valve %s", tostring(c.id)) .. (handle == nil and " (no library valve handle)" or ""))
                end
            end
        end
    end
    return added, skipped
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.3] VEHICLES: the valve handle of a tanker's / bowser's 80 mm water fitting (metal ball valve or the
-- plastic sprayerConnector handle), William 2026-12-21. Only a vehicle whose own Interactive Control config has no
-- control at all: IC's vehicle specialization has switched itself off for that vehicle (InteractiveControl:onPostLoad
-- removes its listeners), so its controller list is free - the click points go into THAT list (IC's own
-- getInteractiveControllerByIndex / state event then find them) and this file's update drives them, as for a
-- placeable. A vehicle with IC controls of its own is left to its XML (SPS_LIQUID_VALVE there, see the Profi II).
-- Found from SPSICPlaceable.update, once the vehicle has finished loading.
-- ---------------------------------------------------------------------------
local function tryVehicle(vehicle, env, ic)
    local spec = vehicle.spec_interactiveControl
    if spec == nil or spec.interactiveControllers == nil or #spec.interactiveControllers > 0 then return end
    local mgr = g_slurryPipeManager
    local lEntry = mgr.getLiquidLaneVehicleEntry ~= nil and mgr:getLiquidLaneVehicleEntry(vehicle) or nil
    local sEntry = mgr.getSprayerVehicleEntry ~= nil and mgr:getSprayerVehicleEntry(vehicle) or nil
    if sEntry ~= nil and sEntry.isLiquidLaneBridge then sEntry = nil end   -- a tanker's bridge: its valve is the lane fitting's
    if lEntry == nil and sEntry == nil then return end
    local data = { interactiveControllers = spec.interactiveControllers, range = SPSICPlaceable.DEFAULT_RANGE, inRange = false, isVehicle = true }
    -- [SPS 1.0.2.3] The click icon loads through target:loadSubSharedI3DFile. A VEHICLE's own one opens a loading task,
    -- and a task that ends after the vehicle has finished loading runs Vehicle:onFinishedLoading a second time
    -- (SpecializationUtil.finishLoadingTask) = "Tried to add existing vehicle ... Failed to register vehicle!" on a
    -- savegame load (log 2026-12-26 00:37, four sprayers). While the controls are built the vehicle gets the same
    -- task-less loader a building has; the field is taken off again below, the class function is untouched.
    vehicle.loadSubSharedI3DFile = function(v, filename, callOnCreate, addToPhysics, callback, callbackTarget, callbackArgs)
        local function onLoaded(target, i3dNode, failedReason, args)
            if v.isDeleted or v.isDeleting then
                if i3dNode ~= nil and i3dNode ~= 0 then delete(i3dNode) end
                i3dNode = 0
            end
            if callback ~= nil then callback(target, i3dNode, failedReason, args) end
        end
        return g_i3DManager:loadSharedI3DFileAsync(filename, callOnCreate, addToPhysics, onLoaded, callbackTarget, callbackArgs)
    end
    local added, skipped = {}, {}
    local try = makeTry(vehicle, data, env, ic, added, skipped)
    for _, c in ipairs(lEntry ~= nil and lEntry.couplings or {}) do
        if c.hasValve ~= false and c.mountNode ~= nil and entityExists(c.mountNode) then
            local handle, def = fittingHandle(c.mountNode)
            try({ fn = "SPS_LIQUID_VALVE", pos = "action_spsICValveClose", neg = "action_spsICValveOpen", def = def,
                  handle = handle, id = c.id },
                string.format("fitting %s", tostring(c.id)) .. (handle == nil and " (no library valve handle)" or ""))
        end
    end
    -- a sprayer's own fitting: its handle is a hand valve in pipe mode (coupling.manualValve, SPSM_SiloFill)
    for _, c in ipairs(sEntry ~= nil and sEntry.couplings or {}) do
        if c.manualValve and c.mountNode ~= nil and entityExists(c.mountNode) then
            local handle, def = fittingHandle(c.mountNode)
            try({ fn = "SPS_SILO_VALVE", pos = "action_spsICValveClose", neg = "action_spsICValveOpen", def = def,
                  handle = handle, id = c.id },
                string.format("sprayer valve %s", tostring(c.id)) .. (handle == nil and " (no library valve handle)" or ""))
        end
    end
    if #data.interactiveControllers == 0 then
        vehicle.loadSubSharedI3DFile = nil
        if data.autoXml ~= nil then data.autoXml:delete() end
        if #skipped > 0 and spsInfo ~= nil then
            spsInfo(string.format("%s %s: no click points - left out: %s", TAG, tostring(vehicle.configFileName), table.concat(skipped, ", ")))
        end
        return
    end
    vehicle.spsICPlaceable = data
    for _, controller in ipairs(data.interactiveControllers) do controller:postLoad(nil) end
    vehicle.loadSubSharedI3DFile = nil
    table.insert(SPSICPlaceable.entries, vehicle)
    if spsInfo ~= nil then
        spsInfo(string.format("%s %s: %d Interactive Control(s) added by SPS: %s%s", TAG, tostring(vehicle.configFileName),
            #data.interactiveControllers, table.concat(added, ", "),
            #skipped > 0 and ("; left out: " .. table.concat(skipped, ", ")) or ""))
    end
end

local scanTimer = 0
local function scanVehicles(dt)
    scanTimer = scanTimer - dt
    if scanTimer > 0 then return end
    scanTimer = 1000
    local mgr, env, ic = g_slurryPipeManager, icEnv(), icManager()
    if mgr == nil or env == nil or ic == nil or env.InteractiveController == nil then return end
    for _, list in ipairs({ mgr.registeredLiquidLaneVehicles or {}, mgr.registeredSprayerVehicles or {} }) do
        for _, e in ipairs(list) do
            local v = e.object
            if v ~= nil and not v.spsICAutoTried and v.finishedLoading == true and not v.isDeleted then
                v.spsICAutoTried = true
                tryVehicle(v, env, ic)
            end
        end
    end
end

-- Vehicle:delete hook (init.lua), BEFORE SPS unregisters the vehicle: the nodeTree with the click nodes goes there,
-- so the controllers go first - and out of IC's list, whose onDelete would delete them a second time.
function SPSICPlaceable.onVehicleDeleted(vehicle)
    local data = vehicle ~= nil and vehicle.spsICPlaceable or nil
    if data == nil or not data.isVehicle then return end
    for i, t in ipairs(SPSICPlaceable.entries) do
        if t == vehicle then table.remove(SPSICPlaceable.entries, i) break end
    end
    local ic = icManager()
    if ic ~= nil then
        local active = ic:getActiveInteractiveController()
        if active ~= nil and active.target == vehicle then ic:setActiveInteractiveController(nil) end
        if data.inRange then ic:setPlayerInRange(false) end
    end
    for i = #data.interactiveControllers, 1, -1 do
        data.interactiveControllers[i]:delete()
        data.interactiveControllers[i] = nil
    end
    if data.autoXml ~= nil then data.autoXml:delete() end
    vehicle.spsICPlaceable = nil
end

function SPSICPlaceable.onPlaceableFinalized(placeable)
    if placeable == nil or placeable.spsICPlaceable ~= nil then return end
    if placeable.spec_interactiveControl ~= nil then return end   -- a later IC version doing placeables itself
    local env, ic = icEnv(), icManager()
    if env == nil or ic == nil or not SPSICPlaceable.schemaDone then return end
    local xmlFile = placeable.xmlFile
    if placeable.components == nil then return end
    local controlsKey = SPSICPlaceable.BASE_KEY .. ".interactiveControls"
    local hasXml = xmlFile ~= nil and xmlFile:hasProperty(controlsKey)

    local data = {
        interactiveControllers = {},
        range   = hasXml and xmlFile:getValue(controlsKey .. "#range", SPSICPlaceable.DEFAULT_RANGE) or SPSICPlaceable.DEFAULT_RANGE,
        inRange = false,
    }

    if hasXml then
        placeable.spsICPlaceable = data
        addTargetFunctions(placeable)
        xmlFile:iterate(controlsKey .. ".interactiveControl", function(_, key)
            mapControlNodes(placeable, xmlFile, key)
            local controller = env.InteractiveController.new(ic.modName, ic.modDirectory)
            -- 127 = the index goes over the network as an Int8 (ICStateValueEvent)
            if #data.interactiveControllers < 127 and controller:loadFromXML(xmlFile, key, placeable, #data.interactiveControllers + 1) then
                table.insert(data.interactiveControllers, controller)
            else
                controller:delete()
                Logging.xmlWarning(xmlFile, "SPS: could not load the Interactive Control '%s'", key)
            end
        end)
    end
    local fromXml = #data.interactiveControllers

    -- the click points SPS adds by itself (only a placeable SPS has couplers / fittings on)
    placeable.spsICPlaceable = data
    addTargetFunctions(placeable)
    local added, skipped = addAutoControls(placeable, data, env, ic)

    if #data.interactiveControllers == 0 then
        if data.autoXml ~= nil then data.autoXml:delete() end
        placeable.spsICPlaceable = nil
        if skipped ~= nil and #skipped > 0 and spsInfo ~= nil then
            spsInfo(string.format("%s %s: no click points - left out: %s", TAG, tostring(placeable.configFileName), table.concat(skipped, ", ")))
        end
        return
    end
    for _, controller in ipairs(data.interactiveControllers) do
        for _, action in ipairs(controller.interactiveActions) do
            -- a <button> without #refNode measures from target.currentUpdateDistance, which only a vehicle has
            if action.inputButton ~= nil and action.node == nil and action.refNode == nil then
                action.refNode = placeable.rootNode
            end
        end
        controller:postLoad(nil)
    end
    table.insert(SPSICPlaceable.entries, placeable)
    if spsInfo ~= nil then
        spsInfo(string.format("%s %s: %d Interactive Control(s) loaded (%d from its XML, added by SPS: %s%s), range %.1f m", TAG,
            tostring(placeable.configFileName), #data.interactiveControllers, fromXml,
            (added ~= nil and #added > 0) and table.concat(added, ", ") or "none",
            (skipped ~= nil and #skipped > 0) and ("; left out: " .. table.concat(skipped, ", ")) or "", data.range))
    end
end

local function releaseActive(placeable)
    local ic = icManager()
    if ic == nil then return end
    local active = ic:getActiveInteractiveController()
    if active ~= nil and active.target == placeable then ic:setActiveInteractiveController(nil) end
end

function SPSICPlaceable.onPlaceableDeleted(placeable)
    local data = placeable ~= nil and placeable.spsICPlaceable or nil
    if data == nil then return end
    for i, p in ipairs(SPSICPlaceable.entries) do
        if p == placeable then table.remove(SPSICPlaceable.entries, i) break end
    end
    releaseActive(placeable)
    if data.inRange then
        local ic = icManager()
        if ic ~= nil then ic:setPlayerInRange(false) end
    end
    for _, controller in ipairs(data.interactiveControllers) do
        controller:delete()
    end
    if data.autoXml ~= nil then data.autoXml:delete() end
    placeable.spsICPlaceable = nil
end

-- a new map load: the placeables of the last one are gone
function SPSICPlaceable.reset()
    SPSICPlaceable.entries = {}
end

-- ---------------------------------------------------------------------------
-- Update (SPSMod:update, this PC only): what the vehicle specialization does from its outdoor trigger
-- ---------------------------------------------------------------------------
local function playerOnFootPos()
    local player = g_localPlayer
    if player == nil or player.rootNode == nil or not entityExists(player.rootNode) then return nil end
    if player.getCurrentVehicle ~= nil and player:getCurrentVehicle() ~= nil then return nil end
    return getWorldTranslation(player.rootNode)
end

local function farmAllowed(placeable)
    local mission = g_currentMission
    if mission == nil or mission.accessHandler == nil then return true end
    return mission.accessHandler:canFarmAccess(mission:getFarmId(), placeable)
end

local function nearAClickPoint(data, px, py, pz)
    local r2 = data.range * data.range
    for _, controller in ipairs(data.interactiveControllers) do
        for _, action in ipairs(controller.interactiveActions) do
            local node = action.node or action.refNode
            if node ~= nil and entityExists(node) then
                local x, y, z = getWorldTranslation(node)
                local dx, dy, dz = x - px, y - py, z - pz
                if dx * dx + dy * dy + dz * dz <= r2 then return true end
            end
        end
    end
    return false
end

function SPSICPlaceable.update(dt)
    if g_dedicatedServer ~= nil then return end
    if SPSInteractiveControl == nil or not SPSInteractiveControl.isLoaded() then return end
    scanVehicles(dt)
    if #SPSICPlaceable.entries == 0 then return end
    local ic = icManager()
    if ic == nil then return end

    local usable = SPSInteractiveControl.localUsable()
    local px, py, pz
    if usable then px, py, pz = playerOnFootPos() end

    for _, placeable in ipairs(SPSICPlaceable.entries) do
        local data = placeable.spsICPlaceable
        local inRange = px ~= nil and nearAClickPoint(data, px, py, pz) and farmAllowed(placeable)

        if inRange then
            if not data.inRange then
                data.inRange = true
                dbg("%s: player in range", tostring(placeable.configFileName))
            end
            ic:setPlayerInRange(true)
            local activeController = nil
            for _, controller in ipairs(data.interactiveControllers) do
                controller:update(false, true, false)
                -- the click icon loads async: a point that woke up before its icon arrived keeps it hidden (IC only
                -- shows the icon on the off -> on change; seen 2026-12-21 on a tank placed with the player next to it)
                for _, action in ipairs(controller.interactiveActions) do
                    local icon = action.clickIconNode
                    if icon ~= nil and action.activated ~= nil and getVisibility(icon) ~= action.activated then
                        setVisibility(icon, action.activated)
                    end
                end
                if controller:updateActiveAction() ~= nil then activeController = controller end
            end
            -- as InteractiveControl:setMissionActiveController
            local missionController = ic:getActiveInteractiveController()
            if activeController ~= nil then
                local text = activeController:getActionText()
                if missionController == nil or (missionController.target == placeable and missionController ~= activeController) then
                    ic:setActiveInteractiveController(activeController)
                    ic:setActionText(text, true)
                elseif missionController == activeController
                    and math.abs(activeController.lastChangeTime - g_currentMission.time) < SPSICPlaceable.TEXT_DIRTY_MS then
                    ic:setActionText(text, true)
                end
            elseif missionController ~= nil and missionController.target == placeable then
                ic:setActiveInteractiveController(nil)
            end
        elseif data.inRange then
            data.inRange = false
            dbg("%s: player out of range", tostring(placeable.configFileName))
            for _, controller in ipairs(data.interactiveControllers) do
                controller:update(false, false, false)   -- hides the click icons
                controller:updateActiveAction()
            end
            releaseActive(placeable)
            ic:setPlayerInRange(false)
        end
    end
end
