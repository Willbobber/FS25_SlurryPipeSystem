-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
-- Version: 1.0.2.1

-- SPSM_SiloFill.lua
-- [SPS 1.0.2.1] Fill an IBC from a silo (William 2026-12-07: "ive bougt a silo added fert a pipe and ibc but no way to
-- fill the ibc, we need a button on the silo that once a pipe is connected and ibc connected we press to fill the ibc").
-- A sprayer-system placeable coupler (fert / herb silo, any <sprayerPipeCoupling> store) connected to an SPS source
-- vehicle (IBC) had a connection but nothing to run it: the flow is driven from a SPRAYER's B / Y (tickSprayerFlow)
-- and neither end is a sprayer. This file adds the missing control: a walk-up prompt at the silo's coupler
-- (SPSSiloFillActivatable below, key SPS_TOGGLE_PUMP = B, the sprayers' own flow key - William 2026-12-07) that starts / stops a server-side transfer silo -> IBC.
-- Works on the connection itself (coupling.isConnected), so a physical pipe and an original-mode hose are the same.
-- Source side = the same two stores tickSprayerFlow reads: a dynamic compartment (selected <tank>) or a plain
-- storage. Free: the liquid is already in the farm's silo. A buying station is refused (no paid path here yet).

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSM_SiloFill 1.0.2.1 loaded") end

SlurryPipeManager.SILO_FILL_LPS = 100   -- litres per second

-- why a fill ended / was refused (4 bits on the wire)
SlurryPipeManager.SILO_FILL_REASON = { NONE = 0, STOPPED = 1, IBC_FULL = 2, SILO_EMPTY = 3, WRONG_PRODUCT = 4, NO_ACCESS = 5, BUY_STATION = 6, GONE = 7, VALVE_CLOSED = 8, TARGET = 9 }
local REASON = SlurryPipeManager.SILO_FILL_REASON
local REASON_TEXT = {
    [REASON.IBC_FULL]      = "sps_siloFillIbcFull",
    [REASON.SILO_EMPTY]    = "sps_siloFillSiloEmpty",
    [REASON.WRONG_PRODUCT] = "sps_siloFillWrongProduct",
    [REASON.NO_ACCESS]     = "sps_siloFillNoAccess",
    [REASON.BUY_STATION]   = "sps_siloFillBuyStation",
    [REASON.VALVE_CLOSED]  = "warning_spsSiloValveClosed",
}

local function alive(vehicle)
    return vehicle ~= nil and not vehicle.isDeleted and vehicle.rootNode ~= nil and vehicle.rootNode ~= 0 and entityExists(vehicle.rootNode)
end

-- the placeable entry + coupling of a coupler id
function SlurryPipeManager:siloFillFindCoupling(placeable, couplingId)
    local entry = placeable ~= nil and self:getSprayerPlaceableEntry(placeable) or nil
    if entry == nil or entry.isSourceVehicle then return nil end
    for _, sc in ipairs(entry.couplings) do
        if sc.id == couplingId then return entry, sc end
    end
    return nil
end

-- the IBC (source vehicle entry) on the far end of this silo coupler, nil when it is anything else
function SlurryPipeManager:siloFillIbcEntry(sc)
    if sc == nil or not sc.isConnected then return nil end
    local partner = sc.connectedPartnerCoupling
    if partner == nil then return nil end
    for _, e in ipairs(self.registeredSprayerPlaceables or {}) do
        if e.isSourceVehicle and alive(e.object) then
            for _, c in ipairs(e.couplings) do
                if c == partner then return e end
            end
        end
    end
    return nil
end

-- What would flow right now. Same answer on the client (prompt text) and the server (the transfer).
-- returns fillType, sourceLevel, comp (dynamic compartment or nil), reason
function SlurryPipeManager:siloFillResolve(entry, sc, ibcEntry, adopt)
    local src = entry.sourceEntry
    if src ~= nil and src.type == SPS_SOURCE_TYPE_BUYING_STATION then return nil, 0, nil, REASON.BUY_STATION end
    if self:siloValveShown(sc) and not sc.ballValveOpen then return nil, 0, nil, REASON.VALVE_CLOSED end
    local ibc, fui = ibcEntry.object, (ibcEntry.sourceEntry ~= nil and ibcEntry.sourceEntry.fillUnitIndex) or 1
    local fillType, level, comp = nil, 0, nil
    local c = self:_sprayerActiveCompartment(sc)
    if c ~= nil and c.dynAllowed ~= nil then
        comp = c
        -- liquid that entered the aggregate storage outside SPS is adopted into free compartments first (server)
        if adopt and (comp.dynFillType == nil or (comp.dynLevel or 0) <= 0) then self:_adoptOrphanSprayerLiquid(entry) end
        fillType, level = comp.dynFillType, comp.dynLevel or 0
    elseif src ~= nil and src.storage ~= nil then
        fillType = sc.restrictFillType or (sc.connectedPartnerCoupling ~= nil and sc.connectedPartnerCoupling.restrictFillType)
            or self:_resolveSourceFillType(src)
        if fillType ~= nil and fillType ~= FillType.UNKNOWN then
            level = src.storage:getFillLevel(fillType) or 0
            if level > 0 and not self:canFarmDrawFromStore(src, ibc) then return fillType, 0, nil, REASON.NO_ACCESS end
        end
    end
    if fillType == nil or fillType == FillType.UNKNOWN or level <= 0.001 then return nil, 0, comp, REASON.SILO_EMPTY end
    if not ibc:getFillUnitSupportsFillType(fui, fillType) or not ibc:getFillUnitAllowsFillType(fui, fillType) then
        return fillType, level, comp, REASON.WRONG_PRODUCT
    end
    if ((ibc:getFillUnitCapacity(fui) or 0) - (ibc:getFillUnitFillLevel(fui) or 0)) <= 0.001 then
        return fillType, level, comp, REASON.IBC_FULL
    end
    return fillType, level, comp, REASON.NONE
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.1] HAND VALVE (William 2026-12-07: "make the valve on the silo only open manually when in phys mode").
-- A <sprayerPipeCoupling manualValve="true"> (the fert / herb silo) with a PHYSICAL pipe on it: its handle no longer
-- swings open on plugging in (SPSHoseItem / SPSM_PhysPipes / applySprayerConnect), the player opens and shuts it with
-- R at the coupler, nothing flows while it is shut (tickSprayerFlow + siloFillResolve) and the pipe will not come off
-- while it is open (physPipeCanDisconnect) - the 80 mm fitting rules, same flag (ballValveOpen). Closed after a
-- reload (not saved). Original mode: the handle follows the connection as before.
-- ---------------------------------------------------------------------------
function SlurryPipeManager:siloValveShown(sc)
    return sc ~= nil and sc.manualValve == true and sc.physPipe ~= nil
end

-- [SPS 1.0.2.3] the hand valve is on every sprayer fitting with a handle: a store's coupler, or a sprayer VEHICLE's
-- own (never an IBC, never a tanker's bridge - that one's valve is its 80 mm fitting's). entry is nil for a vehicle.
function SlurryPipeManager:handValveFindCoupling(object, couplingId)
    local entry, sc = self:siloFillFindCoupling(object, couplingId)
    if sc ~= nil then return entry, sc end
    local vEntry = object ~= nil and self.getSprayerVehicleEntry ~= nil and self:getSprayerVehicleEntry(object) or nil
    if vEntry == nil or vEntry.isLiquidLaneBridge then return nil end
    for _, c in ipairs(vEntry.couplings or {}) do
        if c.id == couplingId then return nil, c end
    end
    return nil
end

function SlurryPipeManager:applySiloValve(placeable, couplingId, open)
    local entry, sc = self:handValveFindCoupling(placeable, couplingId)
    if sc == nil then return end
    open = open == true
    if (sc.ballValveOpen == true) == open then return end
    sc.ballValveOpen = open
    local anim = sc.valveAnim or sc.connectorAnim
    if SPSCouplerAnimator ~= nil and anim ~= nil then SPSCouplerAnimator.play(anim, open and 1 or -1) end
    print(string.format("[SPS PHYS] silo hand valve %s: coupler id=%s of %s", open and "OPEN" or "CLOSED", tostring(sc.id), tostring(placeable.configFileName)))
    if not open and entry ~= nil and g_server ~= nil and self._siloFills ~= nil and self._siloFills[sc] ~= nil then
        self:_siloFillSet(entry, sc, false, SlurryPipeManager.SILO_FILL_REASON.STOPPED)
    end
end

-- R at the coupler (server): set the valve, tell everyone
function SlurryPipeManager:siloValveRequest(placeable, couplingId, open)
    if g_server == nil then return end
    local _, sc = self:handValveFindCoupling(placeable, couplingId)
    if sc == nil or not self:siloValveShown(sc) then return end
    self:applySiloValve(placeable, couplingId, open)
    g_server:broadcastEvent(SPSSiloValveEvent.new(placeable, couplingId, open))
end

-- ---------------------------------------------------------------------------
-- State (every machine) + server control
-- ---------------------------------------------------------------------------
function SlurryPipeManager:applySiloFillState(placeable, couplingId, on, reason)
    local entry, sc = self:siloFillFindCoupling(placeable, couplingId)
    if sc == nil then return end
    sc.siloFillOn = on == true or nil
    if not on and reason ~= nil and REASON_TEXT[reason] ~= nil and g_localPlayer ~= nil and g_currentMission ~= nil
    and sc.mountNode ~= nil and entityExists(sc.mountNode) then
        -- tell whoever stands at the silo why it stopped
        local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
        local cx, cy, cz = getWorldTranslation(sc.mountNode)
        if MathUtil.vector3Length(px - cx, py - cy, pz - cz) < 15 then
            g_currentMission:showBlinkingWarning(g_i18n:getText(REASON_TEXT[reason]), 3000)
        end
    end
end

function SlurryPipeManager:_siloFillSet(entry, sc, on, reason)
    self._siloFills = self._siloFills or {}
    if on then
        self._siloFills[sc] = { entry = entry, litres = 0 }
    else
        local fill = self._siloFills[sc]
        self._siloFills[sc] = nil
        -- [SPS 1.0.2.1] "Fill to" amount resets after each fill (SPSM_FillTarget)
        if self.setFillTargetServer ~= nil and sc.fillTarget ~= nil then self:setFillTargetServer(entry.object, sc.id, nil) end
        if fill ~= nil then
            print(string.format("[SPS SILO] fill ended (reason %d): %.0f l from coupler id=%s of %s", reason or 0, fill.litres,
                tostring(sc.id), tostring(entry.object and entry.object.configFileName)))
        end
    end
    self:applySiloFillState(entry.object, sc.id, on, reason)
    g_server:broadcastEvent(SPSSiloFillEvent.new(entry.object, sc.id, on, reason or REASON.NONE))
end

-- the prompt was pressed (server): start, or stop a running fill
function SlurryPipeManager:siloFillToggle(placeable, couplingId)
    if g_server == nil then return end
    local entry, sc = self:siloFillFindCoupling(placeable, couplingId)
    if sc == nil then return end
    if self._siloFills ~= nil and self._siloFills[sc] ~= nil then
        self:_siloFillSet(entry, sc, false, REASON.STOPPED)
        return
    end
    local ibcEntry = self:siloFillIbcEntry(sc)
    if ibcEntry == nil then return end
    local ft, _, _, reason = self:siloFillResolve(entry, sc, ibcEntry, true)
    if reason ~= REASON.NONE then
        self:applySiloFillState(placeable, couplingId, false, reason)
        g_server:broadcastEvent(SPSSiloFillEvent.new(placeable, couplingId, false, reason))
        return
    end
    print(string.format("[SPS SILO] filling %s with %s from coupler id=%s of %s", tostring(ibcEntry.object.configFileName),
        tostring(g_fillTypeManager:getFillTypeNameByIndex(ft)), tostring(sc.id), tostring(placeable.configFileName)))
    self:_siloFillSet(entry, sc, true, REASON.NONE)
end

-- every frame from SPSMod:update (no-op while nothing is filling)
function SlurryPipeManager:siloFillUpdate(dt)
    if g_server == nil or self._siloFills == nil or next(self._siloFills) == nil then return end
    local ended = nil
    for sc, fill in pairs(self._siloFills) do
        local entry, reason = fill.entry, REASON.NONE
        local ibcEntry = self:siloFillIbcEntry(sc)
        if ibcEntry == nil or entry.object == nil or entry.object.isDeleted then
            reason = REASON.GONE
        else
            local ft, level, comp, why = self:siloFillResolve(entry, sc, ibcEntry, true)
            reason = why
            if reason == REASON.NONE then
                local ibc, dst = ibcEntry.object, ibcEntry.sourceEntry
                local free   = (ibc:getFillUnitCapacity(dst.fillUnitIndex) or 0) - (ibc:getFillUnitFillLevel(dst.fillUnitIndex) or 0)
                -- [SPS 1.0.2.1] "Fill to" amount: stop at the chosen IBC level
                if sc.fillTarget ~= nil then
                    free = math.min(free, sc.fillTarget - (ibc:getFillUnitFillLevel(dst.fillUnitIndex) or 0))
                    if free <= 0.01 then reason = REASON.TARGET end
                end
                local amount = math.min(SlurryPipeManager.SILO_FILL_LPS * dt * 0.001, level, free)
                if amount > 0 and reason == REASON.NONE then
                    -- the silo's mix strength rides along into the IBC's books (as in tickSprayerFlow)
                    if SPSChemMix ~= nil then SPSChemMix.ctx = SPSChemMix.ctxOfEntry(entry.sourceEntry, ft) end
                    if comp ~= nil then
                        self:_dynCompartmentWithdraw(entry, comp, ft, amount)
                    else
                        self:removeFromSource(entry.sourceEntry, amount, ft, ibc)
                    end
                    self:addToSource(dst, amount, ft, ibc)
                    if SPSChemMix ~= nil then SPSChemMix.ctx = nil end
                    fill.litres = fill.litres + amount
                end
            end
        end
        if reason ~= REASON.NONE then
            ended = ended or {}
            ended[sc] = reason
        end
    end
    for sc, reason in pairs(ended or {}) do
        self:_siloFillSet(self._siloFills[sc].entry, sc, false, reason)
    end
end

-- a joining client learns which fills are running
function SlurryPipeManager:siloFillSendJoinState(connection)
    for _, e in ipairs(self.registeredSprayerPlaceables or {}) do
        if not e.isSourceVehicle and e.object ~= nil then
            for _, sc in ipairs(e.couplings) do
                if sc.manualValve and sc.ballValveOpen then connection:sendEvent(SPSSiloValveEvent.new(e.object, sc.id, true)) end
            end
        end
    end
    -- [SPS 1.0.2.3] the hand valves of sprayer vehicles
    for _, e in ipairs(self.registeredSprayerVehicles or {}) do
        if not e.isLiquidLaneBridge and e.object ~= nil and not e.object.isDeleted then
            for _, sc in ipairs(e.couplings or {}) do
                if sc.manualValve and sc.ballValveOpen then connection:sendEvent(SPSSiloValveEvent.new(e.object, sc.id, true)) end
            end
        end
    end
    for sc, fill in pairs(self._siloFills or {}) do
        connection:sendEvent(SPSSiloFillEvent.new(fill.entry.object, sc.id, true, REASON.NONE))
    end
end

-- ---------------------------------------------------------------------------
-- Event: client -> server = "the prompt was pressed"; server -> clients = the new state
-- ---------------------------------------------------------------------------
SPSSiloFillEvent = {}
SPSSiloFillEvent_mt = Class(SPSSiloFillEvent, Event)
InitEventClass(SPSSiloFillEvent, "SPSSiloFillEvent")

function SPSSiloFillEvent.emptyNew()
    return Event.new(SPSSiloFillEvent_mt)
end

function SPSSiloFillEvent.new(object, couplingId, on, reason)
    local self = SPSSiloFillEvent.emptyNew()
    self.object, self.couplingId, self.on, self.reason = object, couplingId, on == true, reason or 0
    return self
end

function SPSSiloFillEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.object)
    streamWriteUIntN(streamId, self.couplingId or 0, 8)
    streamWriteBool(streamId, self.on)
    streamWriteUIntN(streamId, self.reason or 0, 4)
end

function SPSSiloFillEvent:readStream(streamId, connection)
    self.object     = NetworkUtil.readNodeObject(streamId)
    self.couplingId = streamReadUIntN(streamId, 8)
    self.on         = streamReadBool(streamId)
    self.reason     = streamReadUIntN(streamId, 4)
    self:run(connection)
end

function SPSSiloFillEvent:run(connection)
    local mgr = g_slurryPipeManager
    if mgr == nil or self.object == nil then return end
    if not connection:getIsServer() then
        mgr:siloFillToggle(self.object, self.couplingId)
    else
        mgr:applySiloFillState(self.object, self.couplingId, self.on, self.reason)
    end
end

function SPSSiloFillEvent.sendToggle(object, couplingId)
    if g_server ~= nil then
        g_slurryPipeManager:siloFillToggle(object, couplingId)
    else
        g_client:getServerConnection():sendEvent(SPSSiloFillEvent.new(object, couplingId, false, 0))
    end
end

SPSSiloValveEvent = {}
SPSSiloValveEvent_mt = Class(SPSSiloValveEvent, Event)
InitEventClass(SPSSiloValveEvent, "SPSSiloValveEvent")

function SPSSiloValveEvent.emptyNew()
    return Event.new(SPSSiloValveEvent_mt)
end

function SPSSiloValveEvent.new(object, couplingId, open)
    local self = SPSSiloValveEvent.emptyNew()
    self.object, self.couplingId, self.open = object, couplingId, open == true
    return self
end

function SPSSiloValveEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.object)
    streamWriteUIntN(streamId, self.couplingId or 0, 8)
    streamWriteBool(streamId, self.open)
end

function SPSSiloValveEvent:readStream(streamId, connection)
    self.object     = NetworkUtil.readNodeObject(streamId)
    self.couplingId = streamReadUIntN(streamId, 8)
    self.open       = streamReadBool(streamId)
    self:run(connection)
end

function SPSSiloValveEvent:run(connection)
    local mgr = g_slurryPipeManager
    if mgr == nil or self.object == nil then return end
    if not connection:getIsServer() then
        mgr:siloValveRequest(self.object, self.couplingId, self.open)
    else
        mgr:applySiloValve(self.object, self.couplingId, self.open)
    end
end

function SPSSiloValveEvent.sendRequest(object, couplingId, open)
    if g_server ~= nil then
        g_slurryPipeManager:siloValveRequest(object, couplingId, open)
    else
        g_client:getServerConnection():sendEvent(SPSSiloValveEvent.new(object, couplingId, open))
    end
end

-- ---------------------------------------------------------------------------
-- The button on the silo: walk-up prompt at the coupler, own key (SPS_TOGGLE_PUMP, B) so it never fights the R prompts
-- that live on the same coupler. While it is the current prompt it also carries the coupler's tank switch on R.
-- ---------------------------------------------------------------------------
SPSSiloFillActivatable = {}
SPSSiloFillActivatable.__index = SPSSiloFillActivatable
SPSSiloFillActivatable.RADIUS = 3.0    -- metres from the coupler
SPSSiloFillActivatable.BIAS   = 0.5    -- subtracted from its distance: wins over the other prompts of this coupler

function SPSSiloFillActivatable.new(entry, sc)
    local self = setmetatable({}, SPSSiloFillActivatable)
    self.entry, self.sc = entry, sc
    self.activateText = ""
    return self
end

function SPSSiloFillActivatable:delete()
    if g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        g_currentMission.activatableObjectsSystem:removeActivatable(self)
    end
end

function SPSSiloFillActivatable:_node()
    local n = self.sc.mountNode
    if n ~= nil and n ~= 0 and entityExists(n) then return n end
    return nil
end

function SPSSiloFillActivatable:_buildText()
    local mgr, sc = g_slurryPipeManager, self.sc
    local ibcEntry = mgr:siloFillIbcEntry(sc)
    if ibcEntry == nil then return nil end
    local name = ibcEntry.object:getName()
    if sc.siloFillOn then return string.format(g_i18n:getText("action_spsSiloFillStop"), name) end
    local ft, _, _, reason = mgr:siloFillResolve(self.entry, sc, ibcEntry, false)
    local product
    if reason == SlurryPipeManager.SILO_FILL_REASON.VALVE_CLOSED then
        product = g_i18n:getText("hud_spsPumpValveClosed")
    else
        product = ft ~= nil and g_fillTypeManager:getFillTypeTitleByIndex(ft) or g_i18n:getText("sps_infoTankEmpty")
    end
    return string.format(g_i18n:getText("action_spsSiloFillStart"), name, product)
end

function SPSSiloFillActivatable:getIsActivatable()
    if SPSAccess ~= nil and not SPSAccess.localCanUse(self.entry) then return false end
    if g_localPlayer == nil or g_slurryPipeManager == nil then return false end
    local node = self:_node()
    if node == nil then return false end
    local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
    local cx, cy, cz = getWorldTranslation(node)
    if MathUtil.vector3Length(px - cx, py - cy, pz - cz) > SPSSiloFillActivatable.RADIUS then return false end
    local text  = self:_buildText()
    local valve = g_slurryPipeManager:siloValveShown(self.sc)
    if text == nil and not valve then return false end
    self.activateText = text or ""
    self.fillShown    = text ~= nil
    return true
end

function SPSSiloFillActivatable:getDistance(posX, posY, posZ)
    local node = self:_node()
    if node == nil then return math.huge end
    local cx, cy, cz = getWorldTranslation(node)
    return math.max(0, MathUtil.vector3Length(posX - cx, posY - cy, posZ - cz) - SPSSiloFillActivatable.BIAS)
end

function SPSSiloFillActivatable:activate() end
function SPSSiloFillActivatable:deactivate() end

function SPSSiloFillActivatable:run()
    SPSSiloFillEvent.sendToggle(self.entry.object, self.sc.id)
end

function SPSSiloFillActivatable:registerCustomInput(inputContext)
    self._eventIds = {}
    local _, fillId = g_inputBinding:registerActionEvent(InputAction.SPS_TOGGLE_PUMP, self,
        function(target, actionName, inputValue)
            if inputValue > 0 then target:run() end
        end,
        false, true, false, true, nil, true, false)
    if fillId ~= nil then
        g_inputBinding:setActionEventTextPriority(fillId, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(fillId, true)
        self._eventIds.fill = fillId
    end
    -- R while this prompt is the current one: the hand valve when the coupler has one under a pipe, else the
    -- coupler's tank switch. With a hand valve on R the tank switch moves to SPS_SELECT_TANK (Shift+Y, "Next tank").
    local _, valveId = g_inputBinding:registerActionEvent(InputAction.ACTIVATE_OBJECT, self,
        function(target, actionName, inputValue)
            if inputValue <= 0 then return end
            local sc = target.sc
            if g_slurryPipeManager:siloValveShown(sc) then
                SPSSiloValveEvent.sendRequest(target.entry.object, sc.id, not sc.ballValveOpen)
            else
                local sw = sc.tankSwitchActivatable
                if sw ~= nil and sw:getIsActivatable() then sw:run() end
            end
        end,
        false, true, false, true, nil, true, false)
    if valveId ~= nil then
        g_inputBinding:setActionEventTextPriority(valveId, GS_PRIO_VERY_HIGH)
        self._eventIds.valve = valveId
    end
    local _, tankId = g_inputBinding:registerActionEvent(InputAction.SPS_SELECT_TANK, self,
        function(target, actionName, inputValue)
            local sc = target.sc
            local sw = sc.tankSwitchActivatable
            if inputValue > 0 and sw ~= nil and g_slurryPipeManager:siloValveShown(sc) and sw:getIsActivatable() then
                g_slurryPipeManager:requestSprayerTankToggle(target.entry.object, sc.id, false)
            end
        end,
        false, true, false, true, nil, true, false)
    if tankId ~= nil then
        g_inputBinding:setActionEventTextPriority(tankId, GS_PRIO_HIGH)
        self._eventIds.tank = tankId
    end
    -- [SPS 1.0.2.1] "Fill to" amount for the IBC (SPSM_FillTarget): set amounts / typed amount
    if InputAction.SPS_FILL_TARGET ~= nil and g_slurryPipeManager.requestFillTarget ~= nil then
        local _, tgtId = g_inputBinding:registerActionEvent(InputAction.SPS_FILL_TARGET, self,
            function(target, actionName, inputValue)
                if inputValue > 0 and target.fillShown then
                    local m, o, id = g_slurryPipeManager, target.entry.object, target.sc.id
                    m:requestFillTarget(o, id, m:fillTargetNextPreset(o, id))
                end
            end,
            false, true, false, true, nil, true, false)
        if tgtId ~= nil then
            g_inputBinding:setActionEventTextPriority(tgtId, GS_PRIO_HIGH)
            self._eventIds.target = tgtId
        end
        local _, typeId = g_inputBinding:registerActionEvent(InputAction.SPS_FILL_TARGET_TYPE, self,
            function(target, actionName, inputValue)
                if inputValue > 0 and target.fillShown then
                    g_slurryPipeManager:fillTargetAskAmount(target.entry.object, target.sc.id)
                end
            end,
            false, true, false, true, nil, true, false)
        if typeId ~= nil then
            g_inputBinding:setActionEventText(typeId, g_i18n:getText("action_spsFillTargetType"))
            g_inputBinding:setActionEventTextPriority(typeId, GS_PRIO_NORMAL)
            self._eventIds.targetType = typeId
        end
    end
    self:update(0)
end

function SPSSiloFillActivatable:removeCustomInput()
    for _, id in pairs(self._eventIds or {}) do
        g_inputBinding:removeActionEvent(id)
    end
    self._eventIds = nil
end

function SPSSiloFillActivatable:update(dt)
    local ids = self._eventIds
    if ids == nil then return end
    local sc    = self.sc
    local valve = g_slurryPipeManager:siloValveShown(sc)
    local sw    = sc.tankSwitchActivatable
    local canSw = sw ~= nil and sw:getIsActivatable() == true
    if ids.fill ~= nil then
        local show = self.fillShown == true
        if show then g_inputBinding:setActionEventText(ids.fill, self.activateText) end
        g_inputBinding:setActionEventActive(ids.fill, show)
        g_inputBinding:setActionEventTextVisibility(ids.fill, show)
    end
    do
        local show = self.fillShown == true
        if ids.target ~= nil then
            if show then g_inputBinding:setActionEventText(ids.target, g_slurryPipeManager:fillTargetText(self.entry.object, sc.id)) end
            g_inputBinding:setActionEventActive(ids.target, show)
            g_inputBinding:setActionEventTextVisibility(ids.target, show)
        end
        if ids.targetType ~= nil then
            g_inputBinding:setActionEventActive(ids.targetType, show)
            g_inputBinding:setActionEventTextVisibility(ids.targetType, show)
        end
    end
    if ids.valve ~= nil then
        local show = valve or canSw
        if valve then
            g_inputBinding:setActionEventText(ids.valve, g_i18n:getText(sc.ballValveOpen and "action_spsRearValveClose" or "action_spsRearValveOpen"))
        elseif canSw then
            g_inputBinding:setActionEventText(ids.valve, sw.activateText)
        end
        g_inputBinding:setActionEventActive(ids.valve, show)
        g_inputBinding:setActionEventTextVisibility(ids.valve, show)
    end
    if ids.tank ~= nil then
        local show = valve and canSw
        if show then g_inputBinding:setActionEventText(ids.tank, sw.activateText) end
        g_inputBinding:setActionEventActive(ids.tank, show)
        g_inputBinding:setActionEventTextVisibility(ids.tank, show)
    end
end
