-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
-- Version: 1.0.1.5

-- SPSM_Flow.lua
-- FS25_SlurryPipeSystem
--
-- SlurryPipeManager domain module: pump & flow actions, equalise, flow sessions, fill transfer & sources.
-- PURE RELOCATION from scripts/manager/SlurryPipeManager.lua (V1.0.0.8 tag):
-- every function body in this file is byte-identical to the baseline.
-- Loads AFTER the core manager file (see modDesc extraSourceFiles order).

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSM_Flow 1.0.1.8 loaded") end


function SlurryPipeManager:connectionIsFillArm(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then
            for _, arm in ipairs(entry.armEntries) do if arm.isConnected then return true end end
            return false
        end
    end
    return false
end

function SlurryPipeManager:vehicleHasFillArms(vehicle)
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then
            return #entry.armEntries > 0
        end
    end
    return false
end

-- [SPS] Returns sourceEntry, or a shallow-copied view of it carrying
-- restrictFillType when the specific coupling this connection resolved through
-- declares its own #fillType (e.g. BGA500's separate LIQUIDMANURE / DIGESTATE
-- couplers sharing one storage). _resolveSourceFillType/_destAcceptsFillType/
-- resolveStoreDepositFillType all honour restrictFillType. Coupling with no
-- declared fillType (nil) leaves sourceEntry untouched — unrestricted, legacy
-- behaviour.
function SlurryPipeManager:_restrictSourceToCoupling(sourceEntry, coupling)
    if sourceEntry == nil or coupling == nil or coupling.fillType == nil then
        return sourceEntry
    end
    local restricted = {}
    for k, v in pairs(sourceEntry) do restricted[k] = v end
    restricted.restrictFillType = coupling.fillType
    return restricted
end

-- Returns the source entry on the far side of a coupling's connection.
-- Used by conduit pump to find what to pull from / push into.
-- [SPS 1.0.1.8] Pump mixer endpoints (tower mixer). Source = the SPS store whose fill plane contains the agitator tip
-- with the tip below its surface (same test as the agitator loop in SlurryPipeManager:update). Destination = the
-- partner of the first CONNECTED coupler (configuration gates already leave only one registered: coupler 1 without
-- the extension, coupler 2 with it). Pull-out only: never pumps into the store it stands in, and refuses a partner
-- declared flowDirection="FILL" (a draw-only store), as the conduit does for its destination.
-- [SPS 1.0.1.8] The store a pump mixer's agitator tip is submerged in (plane bounds contain the tip, tip below the
-- surface - same test as the agitator loop), or nil. Shared by the flow and the pump HUD (runs on every peer).
function SlurryPipeManager:getPumpMixerStore(entry)
    local tip = entry ~= nil and entry.agitatorTipNode or nil
    if tip == nil or not entityExists(tip) then return nil end
    local tx, ty, tz = getWorldTranslation(tip)
    for _, pEntry in ipairs(self.registeredPlaceables) do
        for _, se in ipairs(self:getStoreSources(pEntry)) do
            if se.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE and se.planeBounds ~= nil
               and SlurryNodeUtil.isNodeInPlaneBounds(tip, se.planeBounds) then
                local surfY = SlurryNodeUtil.getSurfaceWorldY(se, tx, tz)
                if surfY ~= -math.huge and ty <= surfY then return se end
            end
        end
    end
    return nil
end

function SlurryPipeManager:_pumpMixerEndpoints(entry, session)
    local function bail(tag)
        if SPSDebugConfig ~= nil and SPSDebugConfig.isOn("SPSM_Flow") and session ~= nil and session._pmBail ~= tag then
            session._pmBail = tag
            print(string.format("[SPS PUMPMIX] %s: %s", tostring(entry.vehicle and entry.vehicle.configFileName), tag))
        end
        return nil, nil, tag   -- tag: the stop reason, shown by the pump HUD
    end
    local tip = entry.agitatorTipNode
    if tip == nil or not entityExists(tip) then return bail("no agitator tip") end
    local srcEntry = self:getPumpMixerStore(entry)
    if srcEntry == nil then return bail("tip not submerged in a store") end
    local coupling = nil
    for _, c in ipairs(entry.couplingEntries or {}) do
        if c.isConnected and c.connectedPartnerCoupling ~= nil then coupling = c break end
    end
    if coupling == nil then return bail("no connected coupler") end
    local partner = coupling.connectedPartnerCoupling
    if partner.isChainTerminus and partner.chain ~= nil then partner = partner.chain.anchorCoupling or partner end
    if partner ~= nil and partner.flowDirection == "FILL" then return bail("partner is draw-only (flowDirection FILL)") end
    -- [SPS 1.0.1.8] A closed valve on the receiving side stops the flow (William: closing the tanker's manual valve must
    -- stop the pump mixer). MANUAL partner: its own valve; HYDRAULIC: the owning vehicle's cab valve state; NONE (store
    -- couplers, valve-less): never blocks.
    if partner ~= nil and partner.valveType ~= SPS_VALVE_TYPE_NONE then
        local open
        if partner.valveType == SPS_VALVE_TYPE_HYDRAULIC then
            local ownerV = self:_findCouplingOwner(partner)
            local st = ownerV ~= nil and self:getVehicleState(ownerV) or nil
            open = (st ~= nil and st.valveOpen == true) or partner.valveOpen == true
        else
            open = partner.valveOpen == true
        end
        if not open then return bail("receiving coupler's valve is closed") end
    end
    local dstEntry = self:resolveSourceForCouplingPartner(coupling)
    if dstEntry == nil then return bail("partner has no tank / store") end
    if dstEntry == srcEntry or (dstEntry.storage ~= nil and dstEntry.storage == srcEntry.storage) then
        return bail("partner is the store being pumped from")
    end
    if session ~= nil then session._pmBail = nil end
    return srcEntry, dstEntry
end

function SlurryPipeManager:resolveSourceForCouplingPartner(coupling)
    if not coupling.isConnected then return nil end
    local partner = coupling.connectedPartnerCoupling
    if partner == nil then return nil end
    -- Chain terminus: use stored sourceEntry if available, else walk to anchor
    if partner.isChainTerminus then
        if partner.sourceEntry ~= nil then
            if partner._lastSrcLog ~= "stored" then
                partner._lastSrcLog = "stored"
                SlurryPipeManager.logMP(string.format("[SPS MP] resolveSrc(chainTerminus id=%s): stored sourceEntry -> %s",
                    tostring(partner.id), tostring(partner.sourceEntry.vehicle and partner.sourceEntry.vehicle.configFileName or "?")))
            end
            return partner.sourceEntry
        end
        -- sourceEntry not set at chain creation — resolve from anchor on demand
        if partner.chain ~= nil and partner.chain.anchorCoupling ~= nil then
            local anchor = partner.chain.anchorCoupling
            -- [SPS] A chain bridges TWO real endpoints: its anchor (bonded to the
            -- START terminus) and the coupling bonded to its free END terminus.
            -- resolveSourceForCouplingPartner is asked for the source on the OTHER
            -- side of `coupling`. If `coupling` entered via the START terminus then
            -- the anchor IS `coupling` itself (partner_is_self) — the real source is
            -- the FAR end. Only the END-terminus case should resolve to the anchor.
            -- Store-anchored chains are unaffected: the store never pumps through
            -- this path, so only their END terminus is ever resolved.
            local chainObj  = partner.chain
            local segs      = chainObj.segments
            local startTerm = segs and segs[1] and segs[1].chainStartCoupling or nil
            local endTerm   = segs and segs[#segs] and segs[#segs].chainCoupling or nil
            if partner == startTerm and endTerm ~= nil and endTerm.connectedPartnerCoupling ~= nil then
                anchor = endTerm.connectedPartnerCoupling
                if partner._lastSrcLog2 ~= "farend" then
                    partner._lastSrcLog2 = "farend"
                    SlurryPipeManager.logMP(string.format("[SPS MP] resolveSrc(chainTerminus id=%s): START terminus -> resolving FAR end instead of anchor(self)",
                        tostring(partner.id)))
                end
            end
            for _, pEntry in ipairs(self.registeredPlaceables) do
                if pEntry.storeCouplings ~= nil then
                    for _, sc in ipairs(pEntry.storeCouplings) do
                        if sc == anchor then
                            if partner._lastSrcLog ~= "placeable" then
                                partner._lastSrcLog = "placeable"
                                SlurryPipeManager.logMP(string.format("[SPS MP] resolveSrc(chainTerminus id=%s): anchor->placeable store", tostring(partner.id)))
                            end
                            return self:_restrictSourceToCoupling(pEntry.sourceEntry, sc)
                        end
                    end
                end
            end
            for _, vEntry in ipairs(self.registeredVehicles) do
                for _, c in ipairs(vEntry.couplingEntries) do
                    if c == anchor then
                        if partner._lastSrcLog ~= "vehicle" then
                            partner._lastSrcLog = "vehicle"
                            SlurryPipeManager.logMP(string.format("[SPS MP] resolveSrc(chainTerminus id=%s): anchor->vehicle %s",
                                tostring(partner.id), tostring(vEntry.vehicle and vEntry.vehicle.configFileName)))
                        end
                        return self:resolveVehicleSource(vEntry.vehicle)
                    end
                end
            end
        end
        if partner._lastSrcLog ~= "nil" then
            partner._lastSrcLog = "nil"
            SlurryPipeManager.logMP(string.format("[SPS MP] resolveSrc(chainTerminus id=%s): UNRESOLVED (chain=%s anchor=%s)",
                tostring(partner.id), tostring(partner.chain ~= nil),
                tostring(partner.chain ~= nil and partner.chain.anchorCoupling ~= nil)))
        end
        return nil
    end
    -- Partner on a placeable
    for _, pEntry in ipairs(self.registeredPlaceables) do
        if pEntry.storeCouplings ~= nil then
            for _, sc in ipairs(pEntry.storeCouplings) do
                if sc == partner then return self:_restrictSourceToCoupling(pEntry.sourceEntry, sc) end
            end
        end
    end
    -- Partner on a vehicle — resolve that vehicle's fill source
    local target = coupling.connectedTarget
    if target ~= nil then
        for _, vEntry in ipairs(self.registeredVehicles) do
            if vEntry.vehicle == target then
                return self:resolveVehicleSource(vEntry.vehicle)
            end
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Arm/coupling callbacks (stubs kept for future coupling re-addition)
-- ---------------------------------------------------------------------------
function SlurryPipeManager:onPumpStateChanged(vehicle, isPumpRunning)
    SlurryPipeManager.log("onPumpStateChanged: %s -> pumpRunning=%s", tostring(vehicle and vehicle.configFileName), tostring(isPumpRunning))
    local state = self:getVehicleState(vehicle)
    if state ~= nil then
        state.pumpRunning = isPumpRunning == true
    end
end

function SlurryPipeManager:onSelfPumpToggle(vehicle)
    SlurryPipeManager.log("onSelfPumpToggle: %s", tostring(vehicle and vehicle.configFileName))
    local state = self:getVehicleState(vehicle)
    if state == nil then return end
    local newRunning = not (state.pumpRunning == true)
    if g_server ~= nil then
        state.pumpRunning = newRunning
        SPSSelfPumpStateEvent.sendEvent(vehicle, newRunning)
        self:updateActionEventTexts(vehicle)
    else
        -- MP CLIENT: apply locally (server rebroadcast excludes the sender).
        state.pumpRunning = newRunning
        SPSSelfPumpStateEvent.sendEvent(vehicle, newRunning)
        self:updateActionEventTexts(vehicle)
    end
    if vehicle.isClient then
        local entry = self:getVehicleEntry(vehicle)
        if entry ~= nil and entry.engineLoopSample ~= nil then
            if newRunning then
                g_soundManager:playSample(entry.engineLoopSample)
            else
                g_soundManager:stopSample(entry.engineLoopSample)
            end
        end
    end
end

-- Shared PTO/pump toggle used by BOTH the cab action event and the outside
-- ptoControl node, so behaviour is identical in and out of the cab. This is the
-- exact logic that previously lived inline in init.lua's cab pumpCallback.
function SlurryPipeManager:togglePump(vehicle)
    SlurryPipeManager.log("togglePump: %s", tostring(vehicle and vehicle.configFileName))
    if vehicle == nil then return end
    if self:vehicleHasSpreader(vehicle) then
        local root = vehicle:getRootVehicle()
        if root ~= nil and root.getIsMotorStarted ~= nil and not root:getIsMotorStarted() then
            local warning = vehicle:getTurnedOnNotAllowedWarning()
            if warning ~= nil and vehicle.isClient then
                g_currentMission:showBlinkingWarning(warning, 2000)
            end
            return
        end
        if not SlurryPipeSystemOverride.isPTOConnected(vehicle) then
            return
        end
        local state = self:getVehicleState(vehicle)
        if state == nil then return end
        local newPump = not state.pumpRunning
        if g_server ~= nil then
            state.pumpRunning = newPump
            SPSSelfPumpStateEvent.sendEvent(vehicle, newPump)
            if newPump then
                vehicle:setIsTurnedOn(true)
            else
                vehicle:setIsTurnedOn(false)
            end
            self:updateActionEventTexts(vehicle)
        else
            -- MP CLIENT: apply SPS pump state locally (server rebroadcast excludes the
            -- sender). setIsTurnedOn is left to the server — vanilla TurnOnVehicle syncs
            -- the turned-on state back to this client on its own stream.
            state.pumpRunning = newPump
            SPSSelfPumpStateEvent.sendEvent(vehicle, newPump)
            self:updateActionEventTexts(vehicle)
        end
    else
        if not vehicle:getIsTurnedOn() and not vehicle:getCanBeTurnedOn() then
            local warning = vehicle:getTurnedOnNotAllowedWarning()
            if warning ~= nil and vehicle.isClient then
                g_currentMission:showBlinkingWarning(warning, 2000)
            end
            return
        end
        vehicle:setIsTurnedOn(not vehicle:getIsTurnedOn())
        self:updateActionEventTexts(vehicle)
    end
end

-- True when the tanker carries an outside <directionControl> node; used by
-- init.lua to suppress the cab direction control so it lives only at the node.
function SlurryPipeManager:vehicleHasOutsideDirectionControl(vehicle)
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil or entry.outsideControlEntries == nil then return false end
    for _, oc in ipairs(entry.outsideControlEntries) do
        if oc.direction == true then return true end
    end
    return false
end

function SlurryPipeManager:onArmConnected(vehicle, arm) end
function SlurryPipeManager:onArmDisconnected(vehicle, arm) self:stopFlow(vehicle) end

-- ---------------------------------------------------------------------------
-- Action handlers
-- ---------------------------------------------------------------------------
function SlurryPipeManager:onActionToggleFlow(vehicle)
    SlurryPipeManager.log("onActionToggleFlow: %s", tostring(vehicle and vehicle.configFileName))
    local state = self:getVehicleState(vehicle)
    if state == nil then return end
    -- MA: hydraulic hoses must be connected to open the valve
    if not state.valveOpen then
        if not SlurryPipeSystemOverride.isHydraulicsConnected(vehicle) then
            if vehicle.isClient then
                g_currentMission:showBlinkingWarning(g_i18n:getText("warning_spsConnectHydraulics"), 2000)
            end
            return
        end
    end
    -- Block opening the hydraulic valve when engine is off
    if not state.valveOpen then
        local root = vehicle:getRootVehicle()
        if root ~= nil and root.getIsMotorStarted ~= nil and not root:getIsMotorStarted() then
            if vehicle.isClient then
                g_currentMission:showBlinkingWarning(g_i18n:getText("warning_slurryEngineOff"), 2000)
            end
            return
        end
    end
    if g_server ~= nil then
        local newOpen = not state.valveOpen
        state.valveOpen = newOpen
        SlurryFlowStateEvent.sendEvent(vehicle, newOpen)
        self:updateActionEventTexts(vehicle)
    else
        -- MP CLIENT: apply locally (server rebroadcast excludes the sender), else the
        -- next toggle recomputes from stale valveOpen and the valve gets stuck.
        local newOpen = not state.valveOpen
        state.valveOpen = newOpen
        SlurryFlowStateEvent.sendEvent(vehicle, newOpen)
        self:updateActionEventTexts(vehicle)
    end
end

-- Sets the target direction. Server-side, arms a purge when the existing
-- pressure opposes the new direction: the engine then vents to 0 (at purgeTime)
-- before building the new way. If pressure is 0 or already toward the new
-- target, no purge is needed and any in-progress purge is cleared.
-- Routed through here from both onActionToggleDirection (host) and
-- SlurryFlowDirectionEvent:run (dedicated server / client direction sync).
function SlurryPipeManager:applyDirectionAndPurge(vehicle, newDir)
    SlurryPipeManager.log("applyDirectionAndPurge: %s newDir=%s", tostring(vehicle and vehicle.configFileName), tostring(newDir))
    local state = self:getVehicleState(vehicle)
    if state == nil then return end
    local changed = state.direction ~= newDir
    state.direction = newDir
    if g_server ~= nil then
        local targetSign = (newDir == SPS_DIRECTION_DISCHARGE) and 1 or -1
        local p = state.pressure or 0
        state.purging = (p * targetSign < 0)
    end
    -- [SPS 1.0.1.6] Changeover lever. This function is the single funnel every
    -- direction change goes through — local toggle on the host, the MP event on
    -- server and every client, JIP full-state application — so playing the
    -- animation here is inherently SP/MP/dedi-consistent with no extra events.
    -- Only on a real change: redundant re-applications must not re-swing it.
    if changed then
        self:updateDirectionAnimation(vehicle, false)
        -- Top-fill cover gated by the changeover (see installCoverGate): close it when the
        -- new direction puts the lever outside the cover's allowed range. Every peer runs
        -- this funnel with the same state, so each closes it locally (noEventSend).
        if vehicle._spsCoverGateInstalled and vehicle.spec_cover ~= nil
        and (vehicle.spec_cover.state or 0) > 0 and vehicle.setCoverState ~= nil
        and not self:isCoverAllowedAtDirectionPose(vehicle) then
            vehicle:setCoverState(0, true)
        end
    end
end

-- Lever pose (direction-animation time) that the SPS state stands for: 0 = FILL (vacuum),
-- 1 = DISCHARGE (pressure), 0.5 for a centre-off lever while the pump is off. Derived from
-- state, not from the animation, so it is also right on a dedicated server (no visuals).
-- [SPS 1.0.2.2 IC] 2026-12-13 (William, Kotte TSA SPS): with an Interactive Control click point for the direction the
-- changeover lever IS the control - it shows fill / empty as soon as it is clicked and the pump does not move it.
-- Without one: unchanged, centred while the pump is off.
function SlurryPipeManager:directionLeverCentresOff(vehicle, entry)
    if entry == nil or not entry.directionAnimationCentreOff then return false end
    if SPSInteractiveControl ~= nil and SPSInteractiveControl.has ~= nil
       and SPSInteractiveControl.has(vehicle, "SPS_TOGGLE_DIRECTION") then return false end
    return true
end

function SlurryPipeManager:getDirectionPoseTime(vehicle)
    local entry = self:getVehicleEntry(vehicle)
    local state = self:getVehicleState(vehicle)
    if state == nil then return nil end
    local toPressure = state.direction == SPS_DIRECTION_DISCHARGE
    if self:directionLeverCentresOff(vehicle, entry) and state.pumpRunning ~= true then
        return 0.5
    end
    return toPressure and 1 or 0
end

-- The fold time the cover gate presents to the vanilla cover checks. Normally the SPS lever pose. With
-- <pump allowCoverInPressure="true"/> (vehicle._spsCoverGateAnyMode) a pose inside the cover's own limits, so the
-- fold limits never block the cover in either mode - whatever stale foldAnimTime a savegame restored (SPS blocks the
-- fold key, so Foldable's own value can never move again).
function SlurryPipeManager:getCoverGatePose(vehicle)
    local sf = vehicle.spec_foldable
    if vehicle._spsCoverGateAnyMode and sf ~= nil then return sf.toggleCoverMinLimit or 0 end
    return self:getDirectionPoseTime(vehicle)
end

-- True when the vehicle's own <foldingParts toggleCoverMinLimit/MaxLimit> allow the cover at
-- the cover gate's pose (the same rule vanilla Foldable applies to its fold time).
function SlurryPipeManager:isCoverAllowedAtDirectionPose(vehicle)
    local sf = vehicle.spec_foldable
    local pose = self:getCoverGatePose(vehicle)
    if sf == nil or pose == nil then return true end
    return pose >= (sf.toggleCoverMinLimit or 0) and pose <= (sf.toggleCoverMaxLimit or 1)
end

-- [SPS] Cover gate for a tanker whose fold animation is the SPS changeover lever. SPS plays
-- that animation itself, so Foldable's own foldAnimTime never moves and vanilla's
-- toggleCover limits test a stale value (the top fill could open in pressure mode). The
-- instance's cover checks are run with foldAnimTime set to the SPS lever pose for the
-- duration of the call, so the whole vanilla chain (Foldable, Trailer, Pipe, Cover) still
-- decides, on the real pose. When the pose is refused, the warning names the pump mode the
-- cover needs. AI keeps vanilla behaviour (SPS AI-gate convention).
-- anyMode (<pump allowCoverInPressure="true"/>): the pose is one inside the cover limits (getCoverGatePose), so the
-- cover opens in either mode and is never closed on the switch to pressure; the other vanilla checks still apply.
function SlurryPipeManager:installCoverGate(vehicle, anyMode)
    local sf = vehicle.spec_foldable
    if sf == nil or vehicle.spec_cover == nil or not vehicle.spec_cover.hasCovers
    or vehicle.getIsNextCoverStateAllowed == nil or vehicle._spsCoverGateInstalled then
        return
    end
    vehicle._spsCoverGateInstalled = true
    vehicle._spsCoverGateAnyMode = anyMode == true or nil
    local function isAI(v)
        return SlurryPipeSystemOverride ~= nil and SlurryPipeSystemOverride.isAIControlled ~= nil
            and SlurryPipeSystemOverride.isAIControlled(v)
    end
    local function atPose(v, fn, nextState)
        local mgr = g_slurryPipeManager
        local pose = mgr ~= nil and mgr:getCoverGatePose(v) or nil
        if pose == nil or isAI(v) then return fn(v, nextState) end
        local saved = sf.foldAnimTime
        sf.foldAnimTime = pose
        local ok, a, b = pcall(fn, v, nextState)
        sf.foldAnimTime = saved
        if not ok then error(a) end
        return a, b
    end
    local origAllowed = vehicle.getIsNextCoverStateAllowed
    vehicle.getIsNextCoverStateAllowed = function(v, nextState)
        return atPose(v, origAllowed, nextState)
    end
    local origWarning = vehicle.getIsNextCoverStateAllowedWarning
    if origWarning ~= nil then
        vehicle.getIsNextCoverStateAllowedWarning = function(v, nextState)
            local mgr = g_slurryPipeManager
            if mgr ~= nil and not isAI(v) and not mgr:isCoverAllowedAtDirectionPose(v) then
                local min, max = sf.toggleCoverMinLimit or 0, sf.toggleCoverMaxLimit or 1
                if min <= 0 and 0 <= max then return g_i18n:getText("warning_spsSetToVacuum") end
                if min <= 1 and 1 <= max then return g_i18n:getText("warning_spsSetToPressure") end
            end
            return atPose(v, origWarning, nextState)
        end
    end
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.1.6] Changeover-lever animation (<pump directionAnimation="...">).
-- Convention: animation time 0 = FILL (vacuum), 1 = DISCHARGE (pressure).
-- instant=true snaps the pose (registration / savegame restore); false plays
-- the swing (player toggled the lever). Client-side only — a dedicated server
-- has no visuals; each client runs this from the same direction event.
-- ---------------------------------------------------------------------------
function SlurryPipeManager:updateDirectionAnimation(vehicle, instant)
    if vehicle == nil or not vehicle.isClient then return end
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil or entry.directionAnimationName == nil then return end
    local animName = entry.directionAnimationName
    if vehicle.getAnimationExists == nil or not vehicle:getAnimationExists(animName) then
        if not entry._dirAnimWarned then
            entry._dirAnimWarned = true
            print(string.format(
                "[SPS] WARNING: pump directionAnimation '%s' not found in the animations of %s",
                tostring(animName), tostring(vehicle.configFileName)))
        end
        return
    end
    local state = self:getVehicleState(vehicle)
    local toPressure = state ~= nil and state.direction == SPS_DIRECTION_DISCHARGE
    -- [SPS 1.0.2.0] three-position lever: centre (0.5) while the pump is off
    if entry.directionAnimationCentreOff then
        local pumpOn = state ~= nil and state.pumpRunning == true
        if not self:directionLeverCentresOff(vehicle, entry) then pumpOn = true end   -- IC lever: always shows the direction
        local target = (not pumpOn) and 0.5 or (toPressure and 1 or 0)
        entry._dirAnimKey = tostring(pumpOn) .. "/" .. tostring(toPressure)
        if instant then
            if vehicle.setAnimationTime ~= nil then vehicle:setAnimationTime(animName, target, true) end
            return
        end
        if vehicle.getAnimationTime == nil or vehicle.playAnimation == nil or vehicle.setAnimationStopTime == nil then return end
        local t = vehicle:getAnimationTime(animName) or 0
        if math.abs(target - t) < 0.001 then return end
        vehicle:setAnimationStopTime(animName, target)   -- stays set on the animation: re-set on EVERY move
        vehicle:playAnimation(animName, target > t and 1 or -1, t, true)
        return
    end
    if instant then
        if vehicle.setAnimationTime ~= nil then
            vehicle:setAnimationTime(animName, toPressure and 1 or 0, true)
        end
    elseif vehicle.playAnimation ~= nil then
        vehicle:playAnimation(animName, toPressure and 1 or -1, nil, true)
    end
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.0] Named-animation DEMAND counter (Kotte TSA valves).
-- One vehicle animation (time 0 = closed, 1 = open) can be wanted by several
-- things at once: the rear valve, a fill arm in the rubber boot, the liquid
-- coupler valve (valve06 on the TSA is in all three sets). Each caller adds or
-- removes a demand; the animation plays OPEN on the 0->1 transition and CLOSED on
-- the 1->0 transition, so a valve shared by two open paths stays open until the
-- last one lets go. instant=true snaps (registration / savegame restore).
-- Client-side visuals only, like the changeover lever: every peer runs the same
-- state transitions from the same synced state.
-- ---------------------------------------------------------------------------
local function splitNames(str)
    if str == nil or str == "" then return nil end
    local t = {}
    for name in str:gmatch("%S+") do table.insert(t, name) end
    if #t == 0 then return nil end
    return t
end
SlurryPipeManager.splitAnimationNames = splitNames

function SlurryPipeManager:spsAnimDemand(vehicle, animName, delta, instant)
    if vehicle == nil or animName == nil or delta == 0 then return end
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil then return end
    entry._animDemand = entry._animDemand or {}
    local before = entry._animDemand[animName] or 0
    local after  = math.max(0, before + delta)
    entry._animDemand[animName] = after
    local wasOpen, isOpen = before > 0, after > 0
    if wasOpen == isOpen and not instant then return end
    if not vehicle.isClient then return end
    if vehicle.getAnimationExists == nil or not vehicle:getAnimationExists(animName) then
        entry._animWarned = entry._animWarned or {}
        if not entry._animWarned[animName] then
            entry._animWarned[animName] = true
            print(string.format("[SPS] WARNING: animation '%s' not found in the animations of %s",
                tostring(animName), tostring(vehicle.configFileName)))
        end
        return
    end
    if instant then
        if vehicle.setAnimationTime ~= nil then vehicle:setAnimationTime(animName, isOpen and 1 or 0, true) end
    elseif vehicle.playAnimation ~= nil then
        vehicle:playAnimation(animName, isOpen and 1 or -1, nil, true)
    end
end

function SlurryPipeManager:spsAnimDemandList(vehicle, names, delta, instant)
    if names == nil then return end
    for _, n in ipairs(names) do self:spsAnimDemand(vehicle, n, delta, instant) end
end

-- Rear / cab valve: <pump valveAnimation="lever" valveOpenAnimations="a b" valveFillAnimations="c"
-- valveEmptyAnimations="d e"/>. On open: the lever, the common set and the set of the CURRENT
-- direction (direction cannot change while the valve is open, onActionToggleDirection). On close:
-- everything this open put a demand on.
-- One-shot lever swing (<pump valveOpenPulseAnimation / valveClosePulseAnimation>): rewound to 0 and
-- played forward; the animation itself brings the lever back to rest. instant = rest pose only.
function SlurryPipeManager:spsAnimPulse(vehicle, animName, otherName, instant)
    if vehicle == nil or animName == nil or not vehicle.isClient then return end
    if vehicle.getAnimationExists == nil or not vehicle:getAnimationExists(animName) then return end
    if otherName ~= nil and vehicle.stopAnimation ~= nil and vehicle:getAnimationExists(otherName) then
        vehicle:stopAnimation(otherName, true)   -- the two swings share the node: only one drives it
    end
    if vehicle.setAnimationTime ~= nil then vehicle:setAnimationTime(animName, 0, true) end
    if not instant and vehicle.playAnimation ~= nil then vehicle:playAnimation(animName, 1, 0, true) end
end

function SlurryPipeManager:updateValveAnimations(vehicle, instant)
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil then return end
    if entry.valveAnimationName == nil and entry.valveOpenAnimationNames == nil
    and entry.valveFillAnimationNames == nil and entry.valveEmptyAnimationNames == nil
    and entry.valveOpenPulseAnimationName == nil and entry.valveClosePulseAnimationName == nil then return end
    local state = self:getVehicleState(vehicle)
    local open  = state ~= nil and state.valveOpen == true
    if entry._valveAnimOpen == open and not instant then return end
    if instant then
        self:spsAnimPulse(vehicle, entry.valveOpenPulseAnimationName,  nil, true)
        self:spsAnimPulse(vehicle, entry.valveClosePulseAnimationName, nil, true)
    elseif open then
        self:spsAnimPulse(vehicle, entry.valveOpenPulseAnimationName,  entry.valveClosePulseAnimationName, false)
    else
        self:spsAnimPulse(vehicle, entry.valveClosePulseAnimationName, entry.valveOpenPulseAnimationName, false)
    end
    -- release what the previous open asked for
    if entry._valveAnimHeld ~= nil then
        self:spsAnimDemandList(vehicle, entry._valveAnimHeld, -1, instant)
        entry._valveAnimHeld = nil
    end
    if instant then
        -- make sure the pose matches the (possibly zero) demand even on first registration
        local all = {}
        for _, lst in ipairs({ { entry.valveAnimationName }, entry.valveOpenAnimationNames or {},
                               entry.valveFillAnimationNames or {}, entry.valveEmptyAnimationNames or {} }) do
            for _, n in ipairs(lst) do all[n] = true end
        end
        for n in pairs(all) do self:spsAnimDemand(vehicle, n, 0, true) end
    end
    if open then
        local held = {}
        if entry.valveAnimationName ~= nil then table.insert(held, entry.valveAnimationName) end
        for _, n in ipairs(entry.valveOpenAnimationNames or {}) do table.insert(held, n) end
        local toPressure = state.direction == SPS_DIRECTION_DISCHARGE
        for _, n in ipairs((toPressure and entry.valveEmptyAnimationNames or entry.valveFillAnimationNames) or {}) do
            table.insert(held, n)
        end
        self:spsAnimDemandList(vehicle, held, 1, instant)
        entry._valveAnimHeld = held
    end
    entry._valveAnimOpen = open
end

-- Per frame (every peer): the valve state has many writers (cab action, rear control, MP event,
-- savegame restore, forced closes) - watching the state catches them all.
function SlurryPipeManager:tickValveAnimations()
    for _, vEntry in ipairs(self.registeredVehicles) do
        -- three-position changeover lever follows pump on/off + direction (pumpRunning has many writers)
        if vEntry.directionAnimationCentreOff and vEntry.directionAnimationName ~= nil and vEntry.state ~= nil then
            local key = tostring(vEntry.state.pumpRunning == true) .. "/" .. tostring(vEntry.state.direction == SPS_DIRECTION_DISCHARGE)
            if vEntry._dirAnimKey ~= key then self:updateDirectionAnimation(vEntry.vehicle, false) end
        end
        if vEntry.valveAnimationName ~= nil or vEntry.valveOpenAnimationNames ~= nil
        or vEntry.valveFillAnimationNames ~= nil or vEntry.valveEmptyAnimationNames ~= nil
        or vEntry.valveOpenPulseAnimationName ~= nil or vEntry.valveClosePulseAnimationName ~= nil then
            local open = vEntry.state ~= nil and vEntry.state.valveOpen == true
            if vEntry._valveAnimOpen ~= open then self:updateValveAnimations(vEntry.vehicle, false) end
        end
    end
end

-- Rubber boot ports: <rubberBootPort ... armAnimations="valve05 valve06"/> - open while a fill arm is
-- functionally connected to the port (detectArmConnection, runs on every peer), close when it leaves.
function SlurryPipeManager:tickBootPortAnimations()
    for _, rbp in ipairs(self.rubberBootPortEntries) do
        if rbp.armAnimationNames ~= nil and rbp.vehicle ~= nil then
            local connected = false
            for _, vEntry in ipairs(self.registeredVehicles) do
                if vEntry.armEntries ~= nil then
                    for _, arm in ipairs(vEntry.armEntries) do
                        if arm.isConnected and arm.connectedBootPort == rbp then connected = true break end
                    end
                end
                if connected then break end
            end
            if (rbp._armAnimOpen == true) ~= connected then
                rbp._armAnimOpen = connected
                self:spsAnimDemandList(rbp.vehicle, rbp.armAnimationNames, connected and 1 or -1, false)
            end
        end
    end
end

-- Registration: every SPS-driven named animation starts from a known pose, whatever the i3d was saved
-- with (AnimatedVehicle applies no pose at load). Savegame restore may move them again, instantly.
function SlurryPipeManager:snapOwnedAnimations(vehicle)
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil or not vehicle.isClient or vehicle.setAnimationTime == nil then return end
    local function snap(name)
        if name ~= nil and vehicle.getAnimationExists ~= nil and vehicle:getAnimationExists(name) then
            -- [SPS 1.0.2.2] 2026-12-13 (Profi II clamp, William: bought with the handle in the file's closed pose, the
            -- click then ran it the wrong way). A fresh animation is already AT time 0, so setAnimationTime(0) moves
            -- nothing (AnimatedVehicle:setRealAnimationTime -> updateAnimationCurrentTime: dtToUse comes out 0) and the
            -- parts keep the pose the i3d was saved in. Go to the end first, then back: the start pose is really applied.
            vehicle:setAnimationTime(name, 1, true)
            vehicle:setAnimationTime(name, 0, true)
        end
    end
    for _, c in ipairs(entry.couplingEntries or {}) do
        if c.connectorAnim ~= nil and c.connectorAnim.isVanilla then snap(c.connectorAnim.animName) end
        if c.valveAnim ~= nil and c.valveAnim.isVanilla then snap(c.valveAnim.animName) end
    end
    for _, rbp in ipairs(entry.rubberBootPortEntries or {}) do
        for _, n in ipairs(rbp.armAnimationNames or {}) do snap(n) end
        rbp._armAnimOpen = false
    end
    for _, ac in ipairs(entry.animationControlEntries or {}) do snap(ac.animName) end
    entry._animDemand = {}
    entry._valveAnimHeld = nil
    self:updateValveAnimations(vehicle, true)
end

function SlurryPipeManager:onActionToggleDirection(vehicle)
    SlurryPipeManager.log("onActionToggleDirection: %s", tostring(vehicle and vehicle.configFileName))
    local state = self:getVehicleState(vehicle)
    if state == nil then return end
    if state.valveOpen then
        if vehicle.isClient then g_currentMission:showBlinkingWarning(g_i18n:getText("warning_slurryCloseFlowFirst"), 2000) end
        return
    end
    -- MA/Bayern: when direction is set from the CAB (no outside <directionControl>
    -- node), hoses must be connected to change it — same gate as the valves. Vehicles
    -- with an outside direction control reach this handler only via the outside
    -- activatable (SPSPumpControlActivatable / SPSOutsideControlActivatable) and are
    -- intentionally left ungated, so direction can be set at the node with or without
    -- pipes. vehicleHasOutsideDirectionControl is the exact split: it is false only for
    -- cab-controlled tankers, which are the only ones the cab action is registered for.
    if not self:vehicleHasOutsideDirectionControl(vehicle) then
        if not SlurryPipeSystemOverride.isHydraulicsConnected(vehicle) then
            if vehicle.isClient then
                g_currentMission:showBlinkingWarning(g_i18n:getText("warning_spsConnectHydraulics"), 2000)
            end
            return
        end
    end
    local newDir = (state.direction == SPS_DIRECTION_FILL) and SPS_DIRECTION_DISCHARGE or SPS_DIRECTION_FILL
    if g_server ~= nil then
        self:applyDirectionAndPurge(vehicle, newDir)
        SlurryFlowDirectionEvent.sendEvent(vehicle, newDir)
        self:updateActionEventTexts(vehicle)
    else
        -- MP CLIENT: apply locally (server rebroadcast excludes the sender). The purge
        -- arming inside applyDirectionAndPurge is server-gated, so the client only
        -- updates state.direction here.
        self:applyDirectionAndPurge(vehicle, newDir)
        SlurryFlowDirectionEvent.sendEvent(vehicle, newDir)
        self:updateActionEventTexts(vehicle)
    end
end

function SlurryPipeManager:updateActionEventTexts(vehicle)
    if not vehicle.isClient then return end
    if vehicle.spsActionEvents == nil then return end
    local state = self:getVehicleState(vehicle)
    if state == nil then return end
    -- [SPS 1.0.1.8] Eviction watch. Vanilla's addActionEvent evicts an already
    -- registered event when a SELECTED vehicle registers a colliding key later in
    -- the same pass (Vehicle.lua addActionEvent: otherEvent.parentEventsTable ->
    -- removeActionEvent). SPS's controls register on the root's pass BEFORE the
    -- implement passes, so a selected implement whose vanilla key shares our key
    -- (e.g. fold on IMPLEMENT_EXTRA2) silently removes the SPS control. Detect the
    -- dead id and say so once. Skipped while a re-registration is pending
    -- (actionEventUpdateRequested) or the vehicle context is not live, so the
    -- normal enter/attach churn never false-positives.
    local ev   = vehicle.spsActionEvents
    local root = vehicle.rootVehicle or vehicle
    -- Only the chain the local player is sitting in owns live cab events; a parked
    -- tanker's ids are legitimately dead (its events were removed on detach), so
    -- it must never trip the warning.
    local enteredRoot = nil
    if g_localPlayer ~= nil and g_localPlayer.getCurrentVehicle ~= nil then
        enteredRoot = g_localPlayer:getCurrentVehicle()
    end
    if g_inputBinding ~= nil and g_inputBinding.currentContextName == Vehicle.INPUT_CONTEXT_NAME
    and enteredRoot ~= nil and root == enteredRoot
    and root.actionEventUpdateRequested ~= true then
        for _, key in ipairs({ "pumpEventId", "flowEventId", "dirEventId", "spreaderEventId" }) do
            local id = ev[key]
            if id ~= nil and id ~= "" and g_inputBinding.events[id] == nil then
                ev[key] = nil
                if ev._evictWarned ~= true then
                    ev._evictWarned = true
                    print(string.format("[SPS] WARNING: %s on '%s' was removed by a colliding key binding on a selected implement - re-select the tanker, or rebind the clashing key in Options > Controls",
                        tostring(key), tostring(vehicle.configFileName)))
                end
            end
        end
    end
    local pumpType = self:getPumpType(vehicle)
    local pumpId = vehicle.spsActionEvents.pumpEventId
    if pumpId ~= nil then
        local pumpOn
        if self:isVehicleSelfPowered(vehicle) or self:vehicleHasSpreader(vehicle) then
            pumpOn = state.pumpRunning == true
        else
            pumpOn = vehicle.getIsTurnedOn ~= nil and vehicle:getIsTurnedOn()
        end
        local offKey = (pumpType == "HVP") and "action_spsHVPOff" or "action_slurryPumpOff"
        local onKey  = (pumpType == "HVP") and "action_spsHVPOn"  or "action_slurryPumpOn"
        g_inputBinding:setActionEventText(pumpId, pumpOn
            and g_i18n:getText(offKey)
            or  g_i18n:getText(onKey))
    end
    local flowId = vehicle.spsActionEvents.flowEventId
    if flowId ~= nil then
        local flowOpenKey  = self:isVehicleConduit(vehicle) and "action_spsConduitFlowOpen"  or "action_slurryFlowOpen"
        local flowCloseKey = self:isVehicleConduit(vehicle) and "action_spsConduitFlowClose" or "action_slurryFlowClose"
        g_inputBinding:setActionEventText(flowId, state.valveOpen and g_i18n:getText(flowCloseKey) or g_i18n:getText(flowOpenKey))
        g_inputBinding:setActionEventActive(flowId, true)
    end
    local dirId = vehicle.spsActionEvents.dirEventId
    if dirId ~= nil then
        local dirTxt
        if self:isVehicleConduit(vehicle) then
            dirTxt = (state.direction == SPS_DIRECTION_FILL)
                and g_i18n:getText("action_spsConduitDirBtoA")
                or  g_i18n:getText("action_spsConduitDirAtoB")
        elseif pumpType == "HVP" then
            dirTxt = (state.direction == SPS_DIRECTION_FILL)
                and g_i18n:getText("action_spsHVPDirDischarge")
                or  g_i18n:getText("action_spsHVPDirFill")
        else
            dirTxt = (state.direction == SPS_DIRECTION_FILL)
                and g_i18n:getText("action_slurryDirectionDischarge")
                or  g_i18n:getText("action_slurryDirectionFill")
        end
        g_inputBinding:setActionEventText(dirId, dirTxt)
        g_inputBinding:setActionEventActive(dirId, not state.valveOpen)
    end
    local spreaderId = vehicle.spsActionEvents.spreaderEventId
    if spreaderId ~= nil then
        g_inputBinding:setActionEventText(spreaderId, state.spreaderValveOpen
            and g_i18n:getText("action_spsSpreaderClose")
            or  g_i18n:getText("action_spsSpreaderOpen"))
    end
end

-- ---------------------------------------------------------------------------
-- Flow session
-- ---------------------------------------------------------------------------
function SlurryPipeManager:startFlow(vehicle)
    SlurryPipeManager.log("startFlow: %s", tostring(vehicle and vehicle.configFileName))
    if self.activeFlows[vehicle] ~= nil then return end
    local session = self:buildFlowSession(vehicle)
    if session ~= nil then
        self.activeFlows[vehicle] = session
        SlurryDebug.log("startFlow - session started for " .. tostring(vehicle.configFileName))
    end
end

function SlurryPipeManager:stopFlow(vehicle)
    SlurryPipeManager.log("stopFlow: %s", tostring(vehicle and vehicle.configFileName))
    if self.activeFlows[vehicle] ~= nil then
        self.activeFlows[vehicle] = nil
    end
end

-- Returns the resolved drive model for a vehicle: "vacuum" | "HVP" | "conduit" |
-- "openTop", or nil if unregistered.
function SlurryPipeManager:getPumpType(vehicle)
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil then return nil end
    return entry.pumpType
end

-- Fill (suck-in) rate, litres/second, for this vehicle.
function SlurryPipeManager:getFillRate(vehicle)
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil then return SlurryPipeManager.DEFAULT_LITERS_PER_SECOND end
    return entry.fillLitersPerSecond or entry.litersPerSecond or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
end

-- Empty (push-out / spread) rate, litres/second, for this vehicle.
function SlurryPipeManager:getEmptyRate(vehicle)
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil then return SlurryPipeManager.DEFAULT_LITERS_PER_SECOND end
    return entry.emptyLitersPerSecond or entry.litersPerSecond or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
end

-- Vacuum pump sound: slurry01 (filling) until the tank is full, then slurry02
-- (full, higher/dull) for as long as it stays full and the pump runs, and back to
-- slurry01 when emptying. Plays only while the pump is running, only on vacuum
-- tanks, driven by the same fill ratio the pressure model uses.
function SlurryPipeManager:updatePumpSounds(dt)
    for _, entry in ipairs(self.registeredVehicles) do
        local vehicle = entry.vehicle
        if (entry.vacPumpFilling ~= nil or entry.vacPumpFull ~= nil or entry.vacFullAnimationName ~= nil)
           and vehicle ~= nil and vehicle.isClient then
            -- [SPS 1.0.2.0] <sounds fullAnimation="airBall">: the pump's float ball (William 2026-11-04) - DOWN until the
            -- tank reaches the full threshold, then UP over the animation's own length (~1 s), down again when the
            -- level drops below it. Pump on or off: it is a float. Snapped on the first tick (load / savegame).
            if entry.vacFullAnimationName ~= nil and vehicle.playAnimation ~= nil then
                local full = (self:getPressureFillRatio(vehicle, entry) or 0) >= (entry.vacFullThreshold or 0.99)
                if entry._vacBallUp == nil then
                    if vehicle.setAnimationTime ~= nil then vehicle:setAnimationTime(entry.vacFullAnimationName, full and 1 or 0, true) end
                    entry._vacBallUp = full
                elseif entry._vacBallUp ~= full then
                    vehicle:playAnimation(entry.vacFullAnimationName, full and 1 or -1, nil, true)
                    entry._vacBallUp = full
                end
            end
            -- Is the pump running? (same signal the pump action-text uses.)
            local state  = entry.state
            local pumpOn
            if self:isVehicleSelfPowered(vehicle) or self:vehicleHasSpreader(vehicle) then
                pumpOn = state ~= nil and state.pumpRunning == true
            else
                pumpOn = vehicle.getIsTurnedOn ~= nil and vehicle:getIsTurnedOn()
            end

            local desired = "off"
            if pumpOn then
                local fillRatio = self:getPressureFillRatio(vehicle, entry) or 0
                if fillRatio >= (entry.vacFullThreshold or 0.99) then
                    desired = "full"
                else
                    desired = "filling"
                end
            end

            if desired ~= entry._vacSoundState then
                if entry.vacPumpFilling ~= nil and g_soundManager:getIsSamplePlaying(entry.vacPumpFilling) then
                    g_soundManager:stopSample(entry.vacPumpFilling)
                end
                if entry.vacPumpFull ~= nil and g_soundManager:getIsSamplePlaying(entry.vacPumpFull) then
                    g_soundManager:stopSample(entry.vacPumpFull)
                end
                if desired == "filling" and entry.vacPumpFilling ~= nil then
                    g_soundManager:playSample(entry.vacPumpFilling)
                elseif desired == "full" and entry.vacPumpFull ~= nil then
                    g_soundManager:playSample(entry.vacPumpFull)
                end
                entry._vacSoundState = desired
            end
        end
    end
end

-- Resolves the effective pipe/arm flow for a tanker once its valve is confirmed open.
-- Returns (flowDir, scalar):
--   flowDir = SPS_DIRECTION_FILL or SPS_DIRECTION_DISCHARGE, or nil for no flow
--   scalar  = rate multiplier applied to baseLitersPerSecond
--
-- The core of the pressure system: stored pressure drives flow in its built direction
-- whenever |pressure| >= minThreshold, PTO on or off.
--   * FILL: a vacuum at/above minThreshold draws slurry IN. You must build the vacuum to
--     min before any fill starts (so opening the valve + starting the PTO from zero does
--     nothing until min is reached), but once the vacuum exists it fills on its own —
--     including stored vacuum with the PTO already off (taper). [SPS 1.0.2.0 B1] With the
--     pump off and NO liquid at the end of the path (hole), the vacuum instead holds the
--     contents against gravity and the vacuum-held gravity curve below takes over.
--   * DISCHARGE: pressure at/above minThreshold pushes slurry OUT, likewise on stored
--     pressure after the PTO is off (taper).
--   * Exempt endpoint (conduit pump / open-top FRC / fert sprayer, usesPressure=false):
--     legacy pump gate — flows in state.direction at full rate only while the PTO runs.
--   * GRAVITY / BACKFLOW: once the PTO is off AND the stored pressure has bled below
--     minThreshold, a tanker that still holds slurry drains OUT by gravity (DISCHARGE) at
--     gravityFlowScalar until the valve is closed by hand or the tank empties. After a
--     FILL this is the "vacuum falls to nothing, then it flows backwards and empties"
--     behaviour; after a DISCHARGE it continues the drain past the pressure taper.
-- [SPS 1.0.2.0] 2026-11-05 A HOLE THE SLURRY CAN LEAVE THROUGH RIGHT NOW (William: "any open valve can leak poo"; log
-- 01:12:28-01:13:53: valve open, free pipe end, tank 92 % full, PTO on with the lever on FILL -> nothing poured).
-- True when what leaves the tank this tick lands on the ground (GROUND_SPILL: "Pipe leakage" on, bare open coupler or a
-- free pipe end) or in a pit under an open mouth that is ABOVE its surface (pipe end or a tanker's bare coupler). A
-- pipe connected on another coupler that wins the destination, a submerged end and "Pipe leakage" off are not holes.
function SlurryPipeManager:hasOpenPourHole(vehicle)
    local ext = self:resolveExternalSource(vehicle, true)
    if ext == nil then return false end
    if ext.type == SPS_SOURCE_TYPE_GROUND_SPILL then return true end
    if self.physFreeEndSlurrySource == nil then return false end
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil or entry.couplingEntries == nil then return false end
    for _, c in ipairs(entry.couplingEntries) do
        if not c.isConnected and self:couplingHoleValveOpen(entry, c) then
            local se, _, submerged = self:physFreeEndSlurrySource(c)
            if se ~= nil and se == ext and not submerged then return true end
        end
    end
    return false
end

-- [SPS 1.0.2.0] 2026-11-05 RESTRICTED GROUND LEAK (William: "a restricted leak rate would be good"). A leak onto the
-- ground used the tanker's full pump rate x gravityFlowScalar (Supercis: 410 x 0.5 = 205 L/s, 8200 L gone in 40 s).
-- Now the plain gravity leak is LEAK_TANKER_LPS (per vehicle: slurryPipeSystem.flow#leakLitersPerSecond), scaled like
-- before by the vacuum factor and, under pump pressure, by scalar / gravityFlowScalar (full pressure = twice the gravity
-- leak). Never faster than it was. ONLY the ground: a pour into a pit or through a connected pipe keeps its rate.
SlurryPipeManager.LEAK_TANKER_LPS = 100
function SlurryPipeManager:getGroundLeakRateFactor(vehicle, session)
    local ext = self:resolveExternalSource(vehicle, true)
    if ext == nil or ext.type ~= SPS_SOURCE_TYPE_GROUND_SPILL then return 1 end
    local entry = self:getVehicleEntry(vehicle)
    local leak = (entry ~= nil and entry.leakLitersPerSecond) or SlurryPipeManager.LEAK_TANKER_LPS
    local g = (entry ~= nil and entry.pressure ~= nil and entry.pressure.gravityFlowScalar) or SlurryPipeManager.DEFAULT_GRAVITY_FLOW_SCALAR
    local base = ((session ~= nil and (session.baseEmptyLitersPerSecond or session.baseLitersPerSecond))
        or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND) * g
    if leak == nil or leak <= 0 or base <= leak then return 1 end
    return leak / base
end

function SlurryPipeManager:resolveCouplingFlow(vehicle, state, pumpRunning, hasContent)
    -- [SPS 1.0.0.9.20] Direction-aware scalar (see getDirectionalPressureFlowScalar,
    -- SPSM_Pressure 1.0.0.9.1): stored pressure only drives flow in the direction
    -- it was BUILT. Flipping a -2 bar vac tank to Pressure now HOLDS the level
    -- while the purge vents to 0 and the pump builds past +minThreshold, instead
    -- of instantly discharging on the sign-blind |pressure| scalar.
    local pScalar, usesPressure = self:getDirectionalPressureFlowScalar(vehicle, state.direction)

    if not usesPressure then
        if pumpRunning then
            -- [SPS 1.0.2.0 B2] HVP: the line must build its suction / pressure first - litres move only once an open
            -- path's linePressure is at or past minThreshold, at |line| / maxP (SPSM_Pressure getLineFlowScalar).
            -- Conduit pumps, open-top vessels and sprayers keep the legacy pump gate (1.0).
            local entryL = self:getVehicleEntry(vehicle)
            if entryL ~= nil and self.usesLinePressure ~= nil and self:usesLinePressure(entryL) then
                local sL = self:getLineFlowScalar(entryL, state)
                if sL <= 0 then return nil, 0.0 end
                return state.direction, sL
            end
            return state.direction, 1.0
        end
        -- [SPS 1.0.2.2] 2026-12-13 pump tanker (HVP), pump OFF, an open coupler with nothing sealed on it (William,
        -- Kaweco Profi II SPS: "the poo is not coming out by gravity when the valve is open"): the same gravity pour a
        -- vacuum tanker has had since 1.0.2.0 - onto the ground or into a pit under the mouth. Only with such a hole;
        -- a connected pipe and a running pump are untouched.
        local entryG = hasContent == true and self:getVehicleEntry(vehicle) or nil
        -- pump tankers only (usesLinePressure): conduit pumps, open-top vessels and sprayers stay as they were
        if entryG ~= nil and self.usesLinePressure ~= nil and self:usesLinePressure(entryG) and self:hasOpenPourHole(vehicle) then
            local gG = (entryG ~= nil and entryG.pressure ~= nil and entryG.pressure.gravityFlowScalar)
                       or SlurryPipeManager.DEFAULT_GRAVITY_FLOW_SCALAR
            if gG > 0 then return SPS_DIRECTION_DISCHARGE, gG end
        end
        return nil, 0.0
    end

    -- Stored pressure/vacuum at or above threshold drives flow in its built direction.
    -- [SPS 1.0.2.0 B1] William 2026-11-05: "if the tank has a vacuum and we turn the pump off then the vacuum still
    -- pulls on the liquid as it still has a vacuum, it's just the pump doesn't replace any more vac". So a stored
    -- vacuum with the pump off keeps DRAWING while its open path reaches a liquid (pit, store, tanker, water). Only
    -- when the path reaches NO liquid - a bare open coupler, a pipe end in the air (GROUND_SPILL hole) - is there
    -- nothing to pull, and the vacuum gives way to the vacuum-held gravity seep below ("poo seeps out by gravity, the
    -- more that leaves the bigger the air space, the vacuum weakens"). Positive pressure: unchanged.
    -- [SPS 1.0.2.0] 2026-11-05: an open pour hole (hasOpenPourHole) pours by gravity whether the PTO runs or not - a
    -- pump that only cycles air holds nothing back. Asked lazily, once per call. With no such hole every return below
    -- is exactly what it was.
    local pourHole = nil
    local function isPourHole()
        if pourHole == nil then pourHole = (hasContent == true) and self:hasOpenPourHole(vehicle) end
        return pourHole
    end
    if pScalar > 0 then
        if state.direction == SPS_DIRECTION_DISCHARGE then
            if isPourHole() then
                -- pressure pushes ON TOP of gravity: never slower than the plain gravity pour that ran while the
                -- charge was still building (else the rate would drop from 0.5 to 0.15 at minThreshold)
                local eH = self:getVehicleEntry(vehicle)
                local gP = (eH ~= nil and eH.pressure ~= nil and eH.pressure.gravityFlowScalar)
                           or SlurryPipeManager.DEFAULT_GRAVITY_FLOW_SCALAR
                return state.direction, math.max(pScalar, gP)
            end
            return state.direction, pScalar
        end
        if not isPourHole() then
            if pumpRunning then return state.direction, pScalar end
            local extV = self:resolveExternalSource(vehicle)
            if extV ~= nil and extV.type ~= SPS_SOURCE_TYPE_GROUND_SPILL then
                return state.direction, pScalar
            end
        end
        -- FILL with a pour hole: there is nothing to draw through a hole -> the vacuum-held seep below, pump on or off
    end

    -- Pump off - or, since 2026-11-05, an open pour hole with the pump on: gravity backflow OUT while slurry remains.
    if (not pumpRunning or isPourHole()) and hasContent then
        -- [SPS 1.0.2.0 B1] VACUUM-HELD GRAVITY DRAIN replaces the 1.0.0.9.20 seal ("a stored vacuum at/above
        -- minThreshold seals the tank"): gravity runs from the moment a valve path is open, scaled by the vacuum left,
        -- vacFactor = 1 - |p| / maxP. Full vacuum = nothing, and as the vacuum weakens (slow vent + the air-space term
        -- in SPSM_Pressure.applyAirSpaceTerm, fed by the litres leaving here) the flow grows toward the full gravity
        -- rate: a curve, not the old step at -minThreshold. Flipping to Pressure with the pump off on a -2 bar tank
        -- therefore loses slurry while it purges, which is the asked-for behaviour ("an open valve speeds up the purge
        -- and also the poo loss"). Positive pressure below the threshold: vacFactor = 1 (unchanged gravity).
        local vacFactor = 1.0
        do
            local vEntryG = self:getVehicleEntry(vehicle)
            if vEntryG ~= nil and vEntryG.pressure ~= nil and vEntryG.state ~= nil then
                local pG = vEntryG.state.pressure or 0
                if pG < 0 then
                    local maxPG = SlurryPipeManager.pcfgMax(vEntryG.pressure, true)   -- [SPS 1.0.2.0] the vacuum limit
                    vacFactor = math.max(0, 1 - (-pG) / maxPG)
                end
            end
        end
        if state ~= nil then
            local tag = string.format("%.1f", vacFactor)
            if state._b1Trace ~= tag and SPSDebugConfig ~= nil and SPSDebugConfig.isOn("SPSM_Flow") then
                state._b1Trace = tag
                print(string.format("[SPS FLOW] vac-gravity %s factor=%s p=%.2f dir=%s",
                    tostring(vehicle and vehicle.configFileName), tag, (state.pressure or 0), tostring(state.direction)))
            end
        end
        if vacFactor <= 0 then return nil, 0.0 end
        -- [SPS 1.0.2.0] An OPEN coupler with no pipe (or a pipe lying free on the ground) is a hole in the tank: gravity
        -- pours out of it whatever a pipe on another coupler is doing - level equalisation through that pipe or a
        -- pressurising partner do not seal a hole (William 2026-11-04: pipe on the front coupler, rear coupler opened,
        -- "it should come out"). The vacuum seal above still holds the contents in, as it should.
        do
            local ext = self:resolveExternalSource(vehicle)
            if ext ~= nil and ext.type == SPS_SOURCE_TYPE_GROUND_SPILL then
                local entryH = self:getVehicleEntry(vehicle)
                local gH = (entryH ~= nil and entryH.pressure ~= nil and entryH.pressure.gravityFlowScalar)
                           or SlurryPipeManager.DEFAULT_GRAVITY_FLOW_SCALAR
                if gH > 0 then
                    if state ~= nil then state._eqGravSuppressed = false end
                    return SPS_DIRECTION_DISCHARGE, gH * vacFactor      -- [SPS 1.0.2.0 B1] vacuum-held
                end
            end
        end
        -- Head equalisation owns this vehicle this window: defer the one-way
        -- gravity drain so the two mechanisms never move the same slurry.
        if state ~= nil and state._equaliseActive then return nil, 0.0 end
        -- A coupling partner is building/holding pressure or vacuum: flow must wait
        -- for that partner to reach minThreshold, so suppress gravity backflow.
        -- (This is the "press B on the vac tank -> nothing moves until vacuum is
        -- built" behaviour; without it the pump-off partner dribbles out by gravity.)
        if self:_couplingPartnerIsPressurising(vehicle) then
            if SlurryPipeManager.DEBUG and state ~= nil and state._eqGravSuppressed ~= true then
                state._eqGravSuppressed = true
                SlurryPipeManager.log("resolveCouplingFlow: gravity suppressed on %s (coupling partner pressurising)",
                    tostring(vehicle and vehicle.configFileName))
            end
            return nil, 0.0
        end
        if state ~= nil then state._eqGravSuppressed = false end
        local entry = self:getVehicleEntry(vehicle)
        local g = SlurryPipeManager.DEFAULT_GRAVITY_FLOW_SCALAR
        if entry ~= nil and entry.pressure ~= nil and entry.pressure.gravityFlowScalar ~= nil then
            g = entry.pressure.gravityFlowScalar
        end
        if g > 0 then
            return SPS_DIRECTION_DISCHARGE, g * vacFactor               -- [SPS 1.0.2.0 B1] vacuum-held
        end
    end

    return nil, 0.0
end

-- ---------------------------------------------------------------------------
-- Hydraulic head equalisation between two directly-coupled tankers
--
-- When two tankers (or a tanker and a passive open-top vessel) are joined by a
-- direct/strap coupling, BOTH coupling valves are open, and NEITHER side is
-- building or holding pressure/vacuum (pumps off, |pressure| < minThreshold),
-- slurry runs from the higher surface to the lower surface under gravity until
-- both surfaces sit at the same WORLD height. Because the driving signal is
-- surface Y (head), two tanks of different capacity settle at equal head, not
-- equal litres. The same path moves water (WATER<->WATER) unchanged.
--
-- The instant either side builds vacuum (pull) or pressure (push), this stands
-- down: the existing pressure model in resolveCouplingFlow then owns the flow,
-- so a vacuum drains the partner past equilibrium and pressure pushes it back.
--
-- Server-authoritative and THROTTLED (a fixed cadence, not every frame), so it
-- never spikes the main thread. Fill-unit levels replicate to clients via the
-- vanilla FillUnit sync, exactly like the conduit transfer path it mirrors.
--
-- Scope: direct vehicle<->vehicle couplings only. Chain-pipe layouts are
-- deferred until chain server-sync exists (chain isConnected stays client-local
-- server-side, so no flow could be authoritative over a chain yet).
-- ---------------------------------------------------------------------------
SlurryPipeManager.EQUALISE_INTERVAL_MS   = 150      -- throttle cadence (ms)
SlurryPipeManager.EQUALISE_HEAD_DEADBAND = 0.0015   -- m (~1.5 mm): level, stop
-- [SPS 1.0.1.8] Below this many litres a tank counts as EMPTY for every pipe
-- effect gate (arm stream, store inlet). Same threshold tickFlow uses for its
-- own empty test; an exact "> 0" let a float residue keep a stream playing.
SlurryPipeManager.EFFECT_EMPTY_LITRES = 0.001
SlurryPipeManager.EQUALISE_TAPER_HEAD    = 0.30     -- m: head over which rate -> full

-- Surface world-Y for a FILL_VOLUME or STORAGE_PLANE source, or nil when the
-- source carries no readable surface (e.g. a bare FILL_UNIT_ONLY tank).
function SlurryPipeManager:_equaliseSampleSurfaceY(srcEntry)
    if srcEntry == nil then return nil end
    local node
    if srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME then
        node = srcEntry.baseNode or srcEntry.volumeNode
    elseif srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        node = srcEntry.fillPlaneNode
    else
        return nil
    end
    if node == nil or node == 0 or not entityExists(node) then return nil end
    local wx, _, wz = getWorldTranslation(node)
    local y = SlurryNodeUtil.getSurfaceWorldY(srcEntry, wx, wz)
    if y == -math.huge then return nil end
    return y
end

-- A side is "neutral" (gravity may move its contents) when it is NOT actively
-- building/holding usable pressure or vacuum. Pressure-model vehicles are neutral
-- only with the pump off, not purging, and stored pressure below threshold.
-- Non-pressure sides (open-top FRC, conduit) are always neutral.
-- Is this vehicle's pump actually running? Mirrors tickFlow's detection exactly:
-- a self-powered tanker uses state.pumpRunning; a TOWED tanker (tractor PTO) uses
-- the engine turn-on state. Checking only state.pumpRunning misses towed tankers,
-- which is why a towed vac tanker would start moving fluid the instant the PTO
-- engaged instead of waiting for pressure to build.
function SlurryPipeManager:_isPumpOn(vehicle)
    if vehicle == nil then return false end
    if self:isVehicleSelfPowered(vehicle) then
        local state = self:getVehicleState(vehicle)
        return state ~= nil and state.pumpRunning == true
    end
    return vehicle.getIsTurnedOn ~= nil and vehicle:getIsTurnedOn() == true
end

function SlurryPipeManager:_equaliseSideIsNeutral(vehicle)
    if vehicle == nil then return true end
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil then return true end
    local state = entry.state

    -- [SPS 1.0.0.9.21] Pressure-model (vacuum) side FIRST, and gated on stored
    -- pressure ALONE. A vacuum pump acts on the AIR in the tank, not the
    -- liquid — liquid only moves under a pressure differential. So while
    -- |pressure| < minThreshold the liquid is free to find its level, EVEN
    -- while the pump is running the purge/build through the dead band. This
    -- is the full flip sequence: -2 bar tank flipped to Pressure -> level
    -- holds while the purge vents -2 -> -min (directional scalar owns it),
    -- equalises with the coupled source across the -min..+min dead band, and
    -- pressure takes over pushing OUT once +min is reached. The previous
    -- pump-on / purging early-outs kept equalisation dead for the whole
    -- transit, so the level froze from -min to +min instead of levelling.
    if self:usesPressureModel(entry) then
        if state == nil then return true end
        local cfg  = entry.pressure
        local minT = cfg ~= nil and SlurryPipeManager.pcfgThreshold(cfg, (state.pressure or 0) < 0)
            or SlurryPipeManager.DEFAULT_MIN_THRESHOLD
        return math.abs(state.pressure or 0) < minT
    end

    -- [SPS EQ] Non-pressure pumped side (HVP, conduit): the pump moves the
    -- LIQUID directly, so a running pump of any type owns the flow and level
    -- equalisation must never fight it. Open-top FRC / passive vessels have
    -- no pump and fall through to neutral.
    if self:_isPumpOn(vehicle) then return false end

    -- [SPS FM 1.0.1.7] Front-mount proxy: the pump that acts on this tank may
    -- live on a front mount whose hose-connected receiver is THIS vehicle. The
    -- receiver's own state stays neutral (pump/direction belong to the front),
    -- which previously let equalisation fight the front's pumped push — the
    -- observed 43–44% level oscillation on FRC <-> semi. A front mount with
    -- its pump running owns its receiver's level exactly as an onboard pump
    -- would, so the receiver is non-neutral for equalisation purposes.
    for _, fmEntry in ipairs(self.registeredVehicles) do
        if fmEntry.frontMount ~= nil and fmEntry.frontMount.receiver == vehicle then
            if self:_isPumpOn(fmEntry.vehicle) then return false end
        end
    end

    return true
end

-- Current fill level held in a source for the given type.
function SlurryPipeManager:_equaliseSourceLevel(srcEntry, fillType, farmVehicle)
    if srcEntry == nil then return 0 end
    -- [SPS 1.0.1.8] A store the farm may not draw from reads as empty.
    if not self:canFarmDrawFromStore(srcEntry, farmVehicle) then return 0 end
    if srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or srcEntry.type == "FILL_UNIT_ONLY" then
        if srcEntry.vehicle ~= nil then
            return srcEntry.vehicle:getFillUnitFillLevel(srcEntry.fillUnitIndex) or 0
        end
    elseif srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        if srcEntry.storage ~= nil then
            return srcEntry.storage:getFillLevel(fillType) or 0
        end
    end
    return 0
end

-- Free capacity in a destination for the given type.
function SlurryPipeManager:_equaliseDestFree(dstEntry, fillType, farmVehicle)
    if dstEntry == nil then return 0 end
    -- [SPS 1.0.1.8] Equalisation is unpaid gravity flow: a store the farm cannot
    -- access, or one that would turn the litres into a sale, takes nothing here.
    if dstEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE
    and self:getStoreDepositMode(dstEntry, fillType, farmVehicle) ~= "store" then
        return 0
    end
    if dstEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or dstEntry.type == "FILL_UNIT_ONLY" then
        if dstEntry.vehicle ~= nil then
            local cap   = dstEntry.vehicle:getFillUnitCapacity(dstEntry.fillUnitIndex) or 0
            local level = dstEntry.vehicle:getFillUnitFillLevel(dstEntry.fillUnitIndex) or 0
            return cap - level
        end
    elseif dstEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        if dstEntry.storage ~= nil then
            return dstEntry.storage:getFreeCapacity(fillType) or 0
        end
    end
    return 0
end

-- Returns a FILL_VOLUME source for head reads, building one on demand. The cached
-- source from resolveVehicleSource may be FILL_UNIT_ONLY (e.g. it resolved before
-- the fill-volume was ready and the result is cached permanently). For head
-- equalisation we need a real fill plane, so if the cache is not a FILL_VOLUME we
-- try to build one fresh and remember it on the entry. Returns nil if the vehicle
-- genuinely has no usable fill volume.
function SlurryPipeManager:_equaliseHeadSource(vehicle, cached)
    if cached ~= nil and cached.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME then
        return cached
    end
    local e = self:getVehicleEntry(vehicle)
    if e ~= nil and e._eqHeadSource ~= nil then
        return e._eqHeadSource
    end
    if vehicle ~= nil and vehicle.spec_fillVolume ~= nil then
        local fui = (cached ~= nil and cached.fillUnitIndex) or 1
        local fv  = SlurryNodeUtil.buildFillVolumeSource(vehicle, fui)
        if fv ~= nil then
            if e ~= nil then e._eqHeadSource = fv end
            SlurryPipeManager.log("equalise: built on-demand FILL_VOLUME head source for %s (fui=%d)",
                tostring(vehicle.configFileName), fui)
            return fv
        end
    end
    return nil
end

-- World-Y of the slurry surface for a vehicle, for head equalisation.
-- Priority:
--   1) authored surfaceRef (empty/full nodes): lerp(emptyY, fullY, level/capacity).
--      Works for opaque tanks (no fill volume) and is valid server-side. Both
--      sides of a coupling use this when both have a ref, so heads compare cleanly.
--   2) a real fill volume (FRC65 etc. with one) via getSurfaceWorldY.
-- Returns nil if neither is available.
function SlurryPipeManager:_equaliseSurfaceWorldY(vehicle, srcEntry)
    local entry = self:getVehicleEntry(vehicle)
    if entry ~= nil and entry.surfaceRef ~= nil then
        local sr = entry.surfaceRef
        if sr.emptyNode ~= nil and sr.fullNode ~= nil
        and entityExists(sr.emptyNode) and entityExists(sr.fullNode)
        and vehicle ~= nil and vehicle.getFillUnitCapacity ~= nil then
            local fui = (srcEntry ~= nil and srcEntry.fillUnitIndex) or 1
            local cap = vehicle:getFillUnitCapacity(fui) or 0
            local lvl = vehicle:getFillUnitFillLevel(fui) or 0
            local frac = (cap > 0) and math.clamp(lvl / cap, 0, 1) or 0
            local _, eY, _ = getWorldTranslation(sr.emptyNode)
            local _, fY, _ = getWorldTranslation(sr.fullNode)
            return eY + (fY - eY) * frac
        end
    end
    -- Fallback: real fill volume (build on demand if the cache is FILL_UNIT_ONLY).
    local headSrc = self:_equaliseHeadSource(vehicle, srcEntry)
    if headSrc ~= nil then
        return self:_equaliseSampleSurfaceY(headSrc)
    end
    return nil
end

-- Equalise one coupled pair for this pass. Marks both sides _equaliseActive so
-- resolveCouplingFlow defers its one-way gravity drain to us this window.
--
-- DIAGNOSTICS: every early-return reports a reason, change-gated on entryA.state
-- so it prints when the reason changes (not every 150 ms pass). Watch the log key
-- "[SPS PM] equalise" — the eval line shows yA/yB/dY and both fill levels so a
-- collapsed dY (surfaces read equal) or a silent gate is immediately visible.
function SlurryPipeManager:_equalisePair(entryA, couplingA, entryB, couplingB, passSec)
    local vehA, vehB = entryA.vehicle, entryB.vehicle

    -- Change-gated reason logger: prints once when the bail reason changes.
    local function bail(reason)
        if SlurryPipeManager.DEBUG and entryA.state ~= nil and entryA.state._eqLastReason ~= reason then
            entryA.state._eqLastReason = reason
            SlurryPipeManager.log("equalise.skip: %s <-> %s reason=%s",
                tostring(vehA and vehA.configFileName), tostring(vehB and vehB.configFileName), reason)
        end
    end

    -- Both sides must be neutral; otherwise the pressure model owns the flow.
    if not self:_equaliseSideIsNeutral(vehA) then return bail("A_not_neutral") end
    if not self:_equaliseSideIsNeutral(vehB) then return bail("B_not_neutral") end

    local srcA = self:resolveVehicleSource(vehA)
    local srcB = self:resolveVehicleSource(vehB)
    if srcA == nil then return bail("A_src_nil") end
    if srcB == nil then return bail("B_src_nil") end

    -- Head via authored surfaceRef (preferred) or a real fill volume.
    local yA = self:_equaliseSurfaceWorldY(vehA, srcA)
    local yB = self:_equaliseSurfaceWorldY(vehB, srcB)
    if yA == nil then return bail("A_surfaceY_nil(noRef&noVolume)") end
    if yB == nil then return bail("B_surfaceY_nil(noRef&noVolume)") end

    -- Own the pair this window (suppresses gravity backflow on both sides).
    if entryA.state ~= nil then entryA.state._equaliseActive = true end
    if entryB.state ~= nil then entryB.state._equaliseActive = true end

    -- Levels for diagnostics (both sides, raw fill-unit level).
    local lvlA = vehA and vehA.getFillUnitFillLevel and (vehA:getFillUnitFillLevel(srcA.fillUnitIndex) or 0) or -1
    local lvlB = vehB and vehB.getFillUnitFillLevel and (vehB:getFillUnitFillLevel(srcB.fillUnitIndex) or 0) or -1
    local dY = math.abs(yA - yB)

    -- Eval line, change-gated on a coarse signature so it prints on meaningful
    -- change (every ~5 mm of head or ~50 L of level), never every pass.
    if SlurryPipeManager.DEBUG and entryA.state ~= nil then
        local sig = string.format("%.0f|%.0f|%.0f", dY * 200, lvlA / 50, lvlB / 50)
        if entryA.state._eqLastSig ~= sig then
            entryA.state._eqLastSig = sig
            SlurryPipeManager.log("equalise.eval: %s yA=%.3f lvlA=%.0f | %s yB=%.3f lvlB=%.0f | dY=%.3fm (deadband=%.4fm)",
                tostring(vehA and vehA.configFileName), yA, lvlA,
                tostring(vehB and vehB.configFileName), yB, lvlB,
                dY, SlurryPipeManager.EQUALISE_HEAD_DEADBAND)
        end
    end

    if dY <= SlurryPipeManager.EQUALISE_HEAD_DEADBAND then
        -- Surfaces level. Log the settle once on the moving->settled transition.
        if (entryA.state ~= nil and entryA.state._eqWasMoving)
        or (entryB.state ~= nil and entryB.state._eqWasMoving) then
            SlurryPipeManager.log("equalise: settled dY=%.1fmm lvlA=%.0f lvlB=%.0f", dY * 1000, lvlA, lvlB)
        end
        if entryA.state ~= nil then entryA.state._eqWasMoving = false end
        if entryB.state ~= nil then entryB.state._eqWasMoving = false end
        return
    end

    -- Orient high -> low.
    local hiEntry, loEntry, hiSrc, loSrc, hiCoupling, loCoupling
    if yA > yB then
        hiEntry, loEntry       = entryA, entryB
        hiSrc,   loSrc         = srcA,   srcB
        hiCoupling, loCoupling = couplingA, couplingB
    else
        hiEntry, loEntry       = entryB, entryA
        hiSrc,   loSrc         = srcB,   srcA
        hiCoupling, loCoupling = couplingB, couplingA
    end

    -- Honour coupling flowDirection restrictions against the resolved direction.
    if hiCoupling.flowDirection == "FILL" then return bail("hi_flowDir_FILL_only") end
    if loCoupling.flowDirection == "DISCHARGE" then return bail("lo_flowDir_DISCHARGE_only") end

    -- [SPS 1.0.0.9.22] Optional per-coupler hydraulic head gate. A coupler may
    -- declare headHeightNodeName at the highest point of its pipe run; gravity
    -- cannot beat that crest (no siphon for slurry), so flow only runs while
    -- the DRIVING (high) surface is above the crest of BOTH couplers involved.
    -- Node absent = nil = no gate = behaviour unchanged (all existing configs).
    local drivingY = math.max(yA, yB)
    if hiCoupling.headHeightNode ~= nil and entityExists(hiCoupling.headHeightNode) then
        local _, hy, _ = getWorldTranslation(hiCoupling.headHeightNode)
        if drivingY <= hy then return bail("driving_below_hi_headNode") end
    end
    if loCoupling.headHeightNode ~= nil and entityExists(loCoupling.headHeightNode) then
        local _, hy, _ = getWorldTranslation(loCoupling.headHeightNode)
        if drivingY <= hy then return bail("driving_below_lo_headNode") end
    end

    -- fillType comes from the high (source) side; the low side must accept it so
    -- slurry and water never equalise into each other.
    local fillType = self:_resolveSourceFillType(hiSrc)
    if fillType == nil then return bail("hi_fillType_nil(srcLevel<=0?)") end
    if not self:_destAcceptsFillType(loSrc, fillType, loEntry.vehicle) then return bail("lo_rejects_fillType=" .. tostring(fillType)) end

    local sourceLevel = self:_equaliseSourceLevel(hiSrc, fillType, hiEntry.vehicle)
    local destFree    = self:_equaliseDestFree(loSrc, fillType, loEntry.vehicle)
    if sourceLevel <= 0 then return bail("hi_sourceLevel<=0") end
    if destFree <= 0 then return bail("lo_destFree<=0") end
    if entryA.state ~= nil then entryA.state._eqLastReason = nil end

    -- Tapered rate: full configured rate beyond TAPER_HEAD, scaling to zero as the
    -- surfaces converge. Taper + dead-band prevent overshoot for any tank geometry.
    local outRate = hiEntry.emptyLitersPerSecond or hiEntry.litersPerSecond or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
    local inRate  = loEntry.fillLitersPerSecond  or loEntry.litersPerSecond  or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
    local rate    = math.min(outRate, inRate)
    local taper   = math.min(1.0, dY / SlurryPipeManager.EQUALISE_TAPER_HEAD)

    local amount = rate * passSec * taper
    amount = math.min(amount, sourceLevel, destFree)
    if amount <= 0 then return bail("amount<=0") end

    -- Log the start once on the settled->moving transition.
    if (hiEntry.state ~= nil and not hiEntry.state._eqWasMoving) then
        SlurryPipeManager.log("equalise: start hi=%s lo=%s dY=%.3fm fillType=%d",
            tostring(hiEntry.vehicle and hiEntry.vehicle.configFileName),
            tostring(loEntry.vehicle and loEntry.vehicle.configFileName), dY, fillType)
    end
    if hiEntry.state ~= nil then hiEntry.state._eqWasMoving = true end
    if loEntry.state ~= nil then loEntry.state._eqWasMoving = true end

    self:removeFromSource(hiSrc, amount, fillType, hiEntry.vehicle)
    self:addToSource(loSrc, amount, fillType, loEntry.vehicle)
end

-- [SPS 1.0.0.9.22] Resolve the STORE coupling at the far end of a vehicle
-- coupling, for vehicle<->store head equalisation. Direct bez/strap bond:
-- the partner coupling itself (carries .placeable + .sourceEntry). Chain run:
-- the chain's anchor coupling when that anchor is a store coupler. Returns
-- nil for vehicle partners, unresolvable chains, or anything else.
function SlurryPipeManager:_equaliseResolveStoreCoupling(coupling)
    local partner = coupling.connectedPartnerCoupling
    if partner == nil then return nil end
    -- [SPS 1.0.1.8] Chain termini FIRST. A terminus coupling COPIES its anchor's
    -- placeable and sourceEntry (SPSPipeChain lockLivePipe / _loadPipe), so the
    -- direct "partner.placeable ~= nil" test below matched the terminus itself —
    -- which carries no headHeightNode — and every store reached through a chain
    -- was skipped as "store_no_headHeightNode". Walk to the real store coupler:
    -- the chain anchor when the chain was laid from the store, else the far-end
    -- terminus's own partner when the chain was laid from the vehicle.
    if (partner.isChainTerminus or partner.isChainStart) and partner.chain ~= nil then
        local chain  = partner.chain
        local anchor = chain.anchorCoupling
        if anchor ~= nil and anchor.placeable ~= nil and anchor.sourceEntry ~= nil then
            return anchor
        end
        local segs    = chain.segments
        local endTerm = segs and segs[#segs] and segs[#segs].chainCoupling or nil
        local farCpl  = endTerm ~= nil and endTerm ~= partner and endTerm.connectedPartnerCoupling or nil
        if farCpl ~= nil and not farCpl.isChainTerminus and not farCpl.isChainStart
        and farCpl.placeable ~= nil and farCpl.sourceEntry ~= nil then
            return farCpl
        end
        return nil
    end
    if partner.placeable ~= nil and partner.sourceEntry ~= nil then return partner end
    return nil
end

-- [SPS 1.0.0.9.22] Head equalisation between a vehicle and a placeable STORE,
-- opt-in per store coupler: the store coupling MUST declare headHeightNodeName
-- (the highest point of its internal pipe run) or the pair is skipped exactly
-- as all stores were before. Rule, both directions through the coupler: the
-- DRIVING surface must be above the store's head node (a tower riser crest is
-- unbeatable by gravity — no siphon), above the vehicle coupler's own head
-- node when one is declared, and above the receiving surface (equilibrium).
-- Mirrors _equalisePair's maths: same dead band, same taper, same fillType
-- gating; store side reads/writes through the shared source helpers so DM
-- pools, thickness, and deposit fillType conversion all apply as normal.
-- Store rates: the vehicle's configured rates bound the transfer.
function SlurryPipeManager:_equalisePairStore(entryA, couplingA, sc, passSec)
    local vehA = entryA.vehicle

    local function bail(reason)
        if SlurryPipeManager.DEBUG and entryA.state ~= nil and entryA.state._eqLastReason ~= reason then
            entryA.state._eqLastReason = reason
            SlurryPipeManager.log("equalise.skip: %s <-> store(%s) reason=%s",
                tostring(vehA and vehA.configFileName),
                tostring(sc.placeable and sc.placeable.configFileName), reason)
        end
    end

    -- Vehicle side must be neutral (pressure model / pump gates as usual); a
    -- store has no pump and is always neutral.
    if not self:_equaliseSideIsNeutral(vehA) then return bail("A_not_neutral") end

    if sc.headHeightNode == nil or not entityExists(sc.headHeightNode) then
        return bail("store_headNode_missing")
    end

    local srcA = self:resolveVehicleSource(vehA)
    if srcA == nil then return bail("A_src_nil") end
    -- Store source, honouring a per-coupler fillType restriction (BGA-style).
    local srcS = self:_restrictSourceToCoupling(sc.sourceEntry, sc)
    if srcS == nil or srcS.fillPlaneNode == nil or not entityExists(srcS.fillPlaneNode) then
        return bail("store_src_nil")
    end
    -- [SPS 1.0.1.8] A buying station may now carry a fillPlaneNode (arm access).
    -- Equalisation is unpaid gravity flow - never from or into a paid pool.
    if srcS.type == SPS_SOURCE_TYPE_BUYING_STATION then
        return bail("store_is_buyStation(paid)")
    end

    local yA = self:_equaliseSurfaceWorldY(vehA, srcA)
    if yA == nil then return bail("A_surfaceY_nil(noRef&noVolume)") end
    local px, _, pz = getWorldTranslation(srcS.fillPlaneNode)
    local yS = SlurryNodeUtil.getSurfaceWorldY(srcS, px, pz)
    if yS == nil or yS == -math.huge then return bail("store_surfaceY_nil") end

    -- Own the vehicle side this window (suppresses its gravity backflow).
    if entryA.state ~= nil then entryA.state._equaliseActive = true end

    local dY = math.abs(yA - yS)
    if dY <= SlurryPipeManager.EQUALISE_HEAD_DEADBAND then
        if entryA.state ~= nil and entryA.state._eqWasMoving then
            SlurryPipeManager.log("equalise(store): settled dY=%.1fmm", dY * 1000)
            entryA.state._eqWasMoving = false
        end
        return
    end

    -- Orient high -> low and gate on flowDirection restrictions.
    local vehicleIsHigh = yA > yS
    local hiSrc, loSrc
    if vehicleIsHigh then
        hiSrc, loSrc = srcA, srcS
        if couplingA.flowDirection == "FILL" then return bail("veh_flowDir_FILL_only") end
        if sc.flowDirection == "DISCHARGE" then return bail("store_flowDir_DISCHARGE_only") end
    else
        hiSrc, loSrc = srcS, srcA
        if sc.flowDirection == "FILL" then return bail("store_flowDir_FILL_only") end
        if couplingA.flowDirection == "DISCHARGE" then return bail("veh_flowDir_DISCHARGE_only") end
    end

    -- Hydraulic head gates: driving surface must clear the store's crest, and
    -- the vehicle coupler's own crest when it declares one.
    local drivingY = math.max(yA, yS)
    local _, storeHeadY, _ = getWorldTranslation(sc.headHeightNode)
    if drivingY <= storeHeadY then return bail("driving_below_store_headNode") end
    if couplingA.headHeightNode ~= nil and entityExists(couplingA.headHeightNode) then
        local _, vhy, _ = getWorldTranslation(couplingA.headHeightNode)
        if drivingY <= vhy then return bail("driving_below_veh_headNode") end
    end

    -- fillType from the high (source) side; the low side must accept it.
    local fillType = self:_resolveSourceFillType(hiSrc)
    if fillType == nil then return bail("hi_fillType_nil(srcLevel<=0?)") end
    if not self:_destAcceptsFillType(loSrc, fillType, vehA) then return bail("lo_rejects_fillType=" .. tostring(fillType)) end

    local sourceLevel = self:_equaliseSourceLevel(hiSrc, fillType, vehA)
    local destFree    = self:_equaliseDestFree(loSrc, fillType, vehA)
    if sourceLevel <= 0 then return bail("hi_sourceLevel<=0") end
    if destFree <= 0 then return bail("lo_destFree<=0") end
    if entryA.state ~= nil then entryA.state._eqLastReason = nil end

    -- Tapered rate, bounded by the vehicle's configured rates (a store has none).
    local outRate = entryA.emptyLitersPerSecond or entryA.litersPerSecond or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
    local inRate  = entryA.fillLitersPerSecond  or entryA.litersPerSecond  or SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
    local rate    = math.min(outRate, inRate)
    local taper   = math.min(1.0, dY / SlurryPipeManager.EQUALISE_TAPER_HEAD)

    local amount = rate * passSec * taper
    amount = math.min(amount, sourceLevel, destFree)
    if amount <= 0 then return bail("amount<=0") end

    if entryA.state ~= nil and not entryA.state._eqWasMoving then
        SlurryPipeManager.log("equalise(store): start %s %s store dY=%.3fm fillType=%d",
            tostring(vehA and vehA.configFileName), vehicleIsHigh and "->" or "<-", dY, fillType)
        entryA.state._eqWasMoving = true
    end

    self:removeFromSource(hiSrc, amount, fillType, vehA)
    self:addToSource(loSrc, amount, fillType, vehA)
end

-- Server-only, throttled driver. Discovers directly-coupled vehicle pairs whose
-- valves are both open and equalises each by head.
function SlurryPipeManager:updateLevelEqualise(dt)
    if g_server == nil then return end

    self._equaliseAccum = (self._equaliseAccum or 0) + dt
    if self._equaliseAccum < SlurryPipeManager.EQUALISE_INTERVAL_MS then return end
    local passSec = self._equaliseAccum * 0.001
    self._equaliseAccum = 0

    -- Clear the per-vehicle equalise flag, then set it below for vehicles whose
    -- coupling is currently equalising. resolveCouplingFlow reads it to suppress
    -- the one-way gravity drain so the two mechanisms never move the same slurry.
    for _, vEntry in ipairs(self.registeredVehicles) do
        if vEntry.state ~= nil then vEntry.state._equaliseActive = false end
    end

    -- Reusable visited set (cleared, not reallocated). Keyed by an unordered
    -- vehicle-id pair so a pair joined by two couplings (or both ends of a chain)
    -- is processed once per pass.
    local visited = self._equaliseVisited
    if visited == nil then
        visited = {}
        self._equaliseVisited = visited
    else
        for k in pairs(visited) do visited[k] = nil end
    end

    local pairCount = 0
    local connOpenCount = 0   -- connected couplings with valve open (diagnostic)
    for _, vEntry in ipairs(self.registeredVehicles) do
        local vehA = vEntry.vehicle
        -- [SPS 1.0.2.0] a bar with attachedCouplers has no level of its own: the tanker it is hitched to equalises through
        -- the bar's couplers (the far tanker's pass resolves the bar's coupler to the tanker), so the bar never takes part.
        for _, c in ipairs(vEntry.attachedCouplers == true and {} or vEntry.couplingEntries) do
            -- [SPS 1.0.2.0] both ends of the pipe gate the equalisation too (William 2026-11-05: one valve open, the other
            -- shut, and the poo still ran between two tankers - this pass only looked at the near valve).
            if c.isConnected and c.valveOpen and self:couplingPartnerValveOpen(c.connectedPartnerCoupling) then
                connOpenCount = connOpenCount + 1
                -- Resolve the far-end source for this coupling. This walks a chain
                -- to its anchor when the partner is a chain terminus, so the same
                -- path covers direct couplings AND chain-pipe layouts. (In MP this
                -- needs the chain connection visible server-side; single-player is
                -- fine. Returns nil server-side on a dedicated server for chains.)
                local partnerSrc = self:resolveSourceForCouplingPartner(c)
                local partnerVehicle = partnerSrc ~= nil and partnerSrc.vehicle or nil
                local skip = nil
                if partnerSrc == nil then
                    skip = "partner_src_nil(chain not resolvable / not connected server-side)"
                elseif partnerVehicle == nil then
                    -- [SPS 1.0.0.9.22] Vehicle <-> STORE equalisation, opt-in per
                    -- store coupler: only a store coupling that declares
                    -- headHeightNodeName takes part; every other store coupler is
                    -- ignored here exactly as all stores were before.
                    local storeCpl = self:_equaliseResolveStoreCoupling(c)
                    if storeCpl == nil then
                        skip = "partner_not_vehicle(store/unknown)"
                    elseif storeCpl.headHeightNode == nil then
                        skip = "store_no_headHeightNode(ignored)"
                    else
                        local idA = vehA.id or 0
                        local key = idA .. ":store:" .. tostring(storeCpl)
                        if not visited[key] then
                            visited[key] = true
                            pairCount = pairCount + 1
                            self:_equalisePairStore(vEntry, c, storeCpl, passSec)
                        end
                    end
                elseif partnerVehicle == vehA then
                    skip = "partner_is_self"
                else
                    local entryB = self:getVehicleEntry(partnerVehicle)
                    if entryB == nil then
                        skip = "partner_not_registered"
                    else
                        local idA = vehA.id or 0
                        local idB = partnerVehicle.id or 0
                        local key = (idA < idB) and (idA .. ":" .. idB) or (idB .. ":" .. idA)
                        if not visited[key] then
                            visited[key] = true
                            pairCount = pairCount + 1
                            -- couplingB (partner) is used only for flowDirection; the
                            -- connectedPartnerCoupling is the partner coupling (direct)
                            -- or the chain terminus (chain) — either is fine.
                            self:_equalisePair(vEntry, c, entryB, c.connectedPartnerCoupling, passSec)
                        end
                    end
                end
                if skip ~= nil and c._eqDiscReason ~= skip then
                    c._eqDiscReason = skip
                    SlurryPipeManager.logMP(string.format("[SPS MP] equalise NOT paired couplingId=%s on %s — %s",
                        tostring(c.id), tostring(vehA and vehA.configFileName), skip))
                end
            end
        end
    end

    -- Change-gated so we see when equalise pairs appear/disappear, never per pass.
    if (self._eqLastPairCount ~= pairCount or self._eqLastConnOpen ~= connOpenCount) then
        self._eqLastPairCount = pairCount
        self._eqLastConnOpen  = connOpenCount
        SlurryPipeManager.logMP(string.format("[SPS MP] equalise openCouplings=%d activePairs=%d", connOpenCount, pairCount))
    end
end

function SlurryPipeManager:buildFlowSession(vehicle)
    SlurryPipeManager.log("buildFlowSession: %s", tostring(vehicle and vehicle.configFileName))
    local fillLPS  = SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
    local emptyLPS = SlurryPipeManager.DEFAULT_LITERS_PER_SECOND
    local vehicleFillUnit = 1
    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then
            fillLPS  = entry.fillLitersPerSecond  or entry.litersPerSecond or fillLPS
            emptyLPS = entry.emptyLitersPerSecond or entry.litersPerSecond or emptyLPS
            if #entry.armEntries > 0 then
                vehicleFillUnit = entry.armEntries[1].fillUnitIndex
            elseif #entry.couplingEntries > 0 then
                vehicleFillUnit = entry.couplingEntries[1].fillUnitIndex
            end
            break
        end
    end
    local session = {
        vehicle               = vehicle,
        vehicleFillUnit       = vehicleFillUnit,
        baseLitersPerSecond   = emptyLPS,   -- legacy field = empty rate
        baseFillLitersPerSecond  = fillLPS,
        baseEmptyLitersPerSecond = emptyLPS,
    }
    -- [SPS FM 1.0.1.7] Front mount: the tank side of the session is the
    -- hose-connected receiver, never the front's own capacity-0 unit. Seeded
    -- here and revalidated EVERY tick in tickFlow (the receiver can change or
    -- vanish mid-session with attach/hose state).
    local fmEntry = self:getVehicleEntry(vehicle)
    if fmEntry ~= nil and fmEntry.frontMount ~= nil then
        local receiver, _, fui = self:getFrontMountReceiver(vehicle)
        session.isFrontMount = true
        session.tankVehicle = receiver
        if fui ~= nil then session.vehicleFillUnit = fui end
    end
    return session
end

-- ---------------------------------------------------------------------------
-- Arm detection
-- ---------------------------------------------------------------------------
-- [SPS 1.0.1.8] Per frame: ease every skinned rubber boot (docking stations) toward its arm tip, or back to rest.
function SlurryPipeManager:tickBootDeform(dt)
    if SPSBootDeform == nil then return end
    for _, rbp in ipairs(self.rubberBootPortEntries) do
        if rbp.boot ~= nil then SPSBootDeform.tick(rbp, dt) end
    end
end

function SlurryPipeManager:detectArmConnection(vehicle, entry, arm)
    -- If any pipe coupling on this vehicle is connected, the pipe governs.
    -- Arm detection is blocked completely to prevent cab valve from bypassing
    -- the manual valve on the pipe connection.
    -- [SPS 1.0.1.8] FRONT-MOUNT EXCEPTION: a front mount is a pass-through
    -- pump whose arm and coupler are BOTH live by design (the coupler-first
    -- cascade in tickFrontMountArmCascade). No valve bypass is created: the
    -- cab hydraulic valve still gates the arm path, and the coupling's own
    -- manual valve still gates the coupler path independently.
    if entry.frontMount == nil then
        for _, c in ipairs(entry.couplingEntries) do
            if c.isConnected then
                if arm.isConnected then
                    arm.isConnected    = false
                    arm.connectedSource   = nil
                    arm.connectedBootPort = nil
                end
                return
            end
        end
    end

    local state     = entry.state
    local direction = state and state.direction or SPS_DIRECTION_FILL
    local tipType   = arm.tipType or SPS_TIP_TYPE_OPEN_PIT

    local newConnected    = false
    local foundSource     = nil
    local foundBootPort   = nil

    -- Rubber boot detection
    local supportsRubberBoot = (tipType == SPS_TIP_TYPE_RUBBER_BOOT) or (tipType == SPS_TIP_TYPE_RUBBER_BOOT_PIT)
    if supportsRubberBoot and arm.tipNode ~= nil and entityExists(arm.tipNode) then
        local tx, ty, tz   = getWorldTranslation(arm.tipNode)
        local XZ_TOLERANCE = 0.15
        for _, rbpEntry in ipairs(self.rubberBootPortEntries) do
            -- [SPS 1.0.1.8] a docking station riding on a vehicle's frame is not a dock (SPSDockingStation:spsDsStow)
            local rbpStowed = rbpEntry.vehicle ~= nil and rbpEntry.vehicle.spsDsIsStowed ~= nil and rbpEntry.vehicle:spsDsIsStowed()
            if rbpEntry.vehicle ~= vehicle and not rbpStowed and rbpEntry.lowerNode ~= nil and rbpEntry.upperNode ~= nil then
                if entityExists(rbpEntry.lowerNode) and entityExists(rbpEntry.upperNode) then
                    local lx, lowerY, lz = getWorldTranslation(rbpEntry.lowerNode)
                    local _,  upperY, _  = getWorldTranslation(rbpEntry.upperNode)
                    if lowerY > upperY then lowerY, upperY = upperY, lowerY end
                    local xzDist = math.sqrt((tx - lx) * (tx - lx) + (tz - lz) * (tz - lz))
                    -- [SPS 1.0.1.8] skinned boot: let the deform driver see this tip (SPSBootDeform.tick)
                    if rbpEntry.boot ~= nil and SPSBootDeform ~= nil then
                        SPSBootDeform.noteTip(rbpEntry, arm.tipNode, ty, lowerY, upperY, xzDist)
                    end
                    if ty >= lowerY and ty <= upperY and xzDist <= XZ_TOLERANCE then
                        newConnected  = true
                        foundBootPort = rbpEntry
                        -- [SPS 1.0.1.8] wake a frozen docking station: its washable / wearable ticks (dirt + wear
                        -- with use, SPSDockingStation:spsDsGetUsageLevel) only run while the vehicle is active
                        if rbpEntry.vehicle ~= nil and rbpEntry.vehicle.spsDsGetUsageLevel ~= nil then
                            rbpEntry.vehicle:raiseActive()
                        end
                        break
                    end
                end
            end
        end
    end

    -- Open pit detection
    local supportsOpenPit = (tipType == SPS_TIP_TYPE_OPEN_PIT) or (tipType == SPS_TIP_TYPE_RUBBER_BOOT_PIT)
    if supportsOpenPit and not newConnected and arm.centreNode ~= nil then
        local THRESHOLD   = 0.08
        local centreX, centreY, centreZ = getWorldTranslation(arm.centreNode)

        for _, sourceEntry in ipairs(self.sourceEntries) do
            if sourceEntry.vehicle == vehicle then continue end

            -- XZ check: shape-based bounds for STORAGE_PLANE, fixed radius for FILL_VOLUME.
            local xzOk = false
            if sourceEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
                local bounds = sourceEntry.planeBounds
                if bounds == nil then continue end
                if bounds.shape == "round" then
                    local bx, _, bz = getWorldTranslation(bounds.centreNode)
                    local dx = centreX - bx
                    local dz = centreZ - bz
                    xzOk = (dx * dx + dz * dz) <= (bounds.radius * bounds.radius)
                elseif bounds.shape == "rectangle" then
                    local lx, _, lz = worldToLocal(bounds.centreNode, centreX, centreY, centreZ)
                    xzOk = lx >= bounds.minX and lx <= bounds.maxX and lz >= bounds.minZ and lz <= bounds.maxZ
                end
            elseif sourceEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME then
                local bx, _, bz = getWorldTranslation(sourceEntry.baseNode)
                local dx = centreX - bx
                local dz = centreZ - bz
                local r = SlurryPipeManager.FILL_VOLUME_SEARCH_RADIUS
                xzOk = (dx * dx + dz * dz) <= (r * r)
            elseif sourceEntry.type == SPS_SOURCE_TYPE_BUYING_STATION then
                -- [SPS 1.0.1.8] Paid pool (buying station with an authored <fillPlane>):
                -- FILL only - a buying station is never a destination, and a station
                -- without plane bounds stays pipe-only. The draw is charged per litre by
                -- transferFillFromBuyingStation, which tickFlow already routes every
                -- buying-station external source through.
                if direction ~= SPS_DIRECTION_FILL or sourceEntry.planeBounds == nil then continue end
                xzOk = SlurryNodeUtil.isNodeInPlaneBounds(arm.centreNode, sourceEntry.planeBounds)
            end
            if not xzOk then continue end

            local surfaceY = SlurryNodeUtil.getSurfaceWorldY(sourceEntry, centreX, centreZ)
            if surfaceY == -math.huge then continue end

            local valid = false
            if direction == SPS_DIRECTION_FILL then
                -- Centre node must be below the surface: nozzle is submerged
                valid = surfaceY > centreY + THRESHOLD
            else
                -- Centre node must be above the surface: nozzle is over the liquid
                valid = centreY > surfaceY + THRESHOLD
            end

            if valid then
                newConnected = true
                foundSource  = sourceEntry
                break
            end
        end
    end

    -- Water plane detection (only if not already connected)
    if supportsOpenPit and not newConnected and arm.centreNode ~= nil and g_waterPlaneManager ~= nil then
        local THRESHOLD = 0.08
        local centreX, centreY, centreZ = getWorldTranslation(arm.centreNode)
        
        -- Find water plane at this position
        local waterPlane = g_waterPlaneManager:findWaterPlaneAtPosition(centreX, centreZ)
        
        if waterPlane ~= nil then
            local valid = false
            
            if direction == SPS_DIRECTION_FILL then
                -- Fill: centre node must be below water surface (submerged)
                valid = centreY < waterPlane.waterY - THRESHOLD
            else
                -- Discharge: centre node must be above water surface
                valid = centreY > waterPlane.waterY + THRESHOLD
            end
            
            if valid then
                -- Create infinite water source
                local waterSource = g_waterPlaneManager:createWaterSource(waterPlane)
                newConnected = true
                foundSource = waterSource
            end
        end
    end

    local prevConnected   = arm.isConnected
    arm.isConnected       = newConnected
    arm.connectedSource   = foundSource
    arm.connectedBootPort = foundBootPort

    -- [SPS PERF 2026-09-08] The [SPS ARMDIAG] and [SPS FRCDIAG] blocks that lived
    -- here were removed: both questions they answered are closed, and FRCDIAG built
    -- per-source format strings for every arm every 3rd tick on every peer BEFORE
    -- its change-gate (with logMP dead under MP_DEBUG=false) — pure GC/CPU churn.
    -- Rebuild from git history behind an SPSDebugConfig channel if ever needed.

    if prevConnected ~= newConnected then
        SlurryPipeManager.log("detectArmConnection: %s arm %s -> %s",
            tostring(vehicle and vehicle.configFileName), tostring(prevConnected),
            newConnected and "CONNECTED" or "DISCONNECTED")
        if newConnected then
            self:onArmConnected(vehicle, arm)
        else
            self:onArmDisconnected(vehicle, arm)
        end
    end

    -- Prefer this arm's own effect set (per-arm embedded effects); fall back to the
    -- legacy single shared effect for nodeTree / single-effect embedded configs.
    local armEffects = arm.pipeEffects or entry.pipeEffects
    if armEffects ~= nil then
        local valveOpen   = state ~= nil and state.valveOpen or false
        local fillLevel   = vehicle.getFillUnitFillLevel ~= nil and vehicle:getFillUnitFillLevel(arm.fillUnitIndex) or 0
        -- The stream follows actual flow, which is pressure-driven (not the PTO),
        -- and shows in BOTH directions: a discharge stream out, or a suction
        -- stream while filling. For an exempt endpoint the scalar is 1.0 so it
        -- behaves as a simple on/off with the valve.
        -- [SPS 1.0.0.9.20] Direction-aware: no stream during the hold window
        -- (stored pressure opposing the selected direction) — visuals now match
        -- the gated flow instead of showing a discharge driven by a vacuum.
        -- [SPS 1.0.1.4] Ask the SAME resolver the flow uses instead of forming a
        -- second opinion. getDirectionalPressureFlowScalar returns 0.0 whenever
        -- |pressure| < minThreshold (SPSM_Pressure), which is EXACTLY the regime
        -- resolveCouplingFlow drains in: pump off + pressure spent + content left
        -- flows out at gravityFlowScalar. Gating the visual on the pressure scalar
        -- alone therefore killed the stream for the whole of a gravity unload into
        -- a pit — slurry moved, nothing rendered. tickFlow drives this arm from
        -- resolveCouplingFlow, so the effect now asks that question and no other.
        local flowDir, flowScalar = nil, 0
        if state ~= nil then
            flowDir, flowScalar = self:resolveCouplingFlow(
                vehicle, state, self:_isPumpOn(vehicle), fillLevel > 0)
        end
        -- Direction from the RESOLVED flow, not the cab selector: a gravity drain
        -- is DISCHARGE even while the selector still reads FILL.
        -- [SPS 1.0.1.8] William's rule (2026-09-25): a pipe effect shows ONLY while
        -- liquid is being UNLOADED and only while there is liquid to move. The old
        -- "suction stream while filling" branch (foundSource ~= nil) is gone — a
        -- water pool fill showed a stream pouring nowhere. Empty test uses the
        -- mod's 0.001 L convention (tickFlow :2731) instead of an exact zero, so a
        -- float residue after a drain no longer keeps the stream alive.
        local isDischarge = flowDir == SPS_DIRECTION_DISCHARGE
        -- [SPS 1.0.2.0] William 2026-11-02: no stream while the arm sits in a RUBBER BOOT - the stream was visible
        -- through the boot (sealed connection, nothing to see). connectedBootPort is the boot port this arm docked
        -- in (detectArmConnection above); a boot-less arm (open pit, water) keeps its stream.
        local shouldPlay  = arm.isConnected and valveOpen
            and isDischarge and flowScalar > 0
            and fillLevel > SlurryPipeManager.EFFECT_EMPTY_LITRES
            and arm.connectedBootPort == nil
        if shouldPlay then
            if not arm.effectPlaying then
                local effectFillType = vehicle:getFillUnitFillType(arm.fillUnitIndex)
                if effectFillType == nil or effectFillType == FillType.UNKNOWN then
                    effectFillType = FillType.LIQUIDMANURE
                end
                -- Apply material matching the current fluid before starting effects
                local pe = armEffects[1]
                if pe ~= nil then
                    local mat = SlurryPipeManager.pipeEffectMaterialFor ~= nil and SlurryPipeManager.pipeEffectMaterialFor(effectFillType) or nil
                    if mat ~= nil then
                        setMaterial(pe.node, mat, 0)
                    elseif effectFillType == FillType.WATER and g_spsWaterMaterial ~= nil then
                        setMaterial(pe.node, g_spsWaterMaterial, 0)
                    elseif g_spsSlurryMaterial ~= nil then
                        setMaterial(pe.node, g_spsSlurryMaterial, 0)
                    end
                    pe.hasValidMaterial = true
                    pe.useBaseMaterial  = true
                end
                g_effectManager:setEffectTypeInfo(armEffects, effectFillType)
                g_effectManager:startEffects(armEffects)
                arm.effectPlaying = true
            end
            -- Update stream distance: nozzle to slurry surface
            if arm.centreNode ~= nil and foundSource ~= nil then
                -- [SPS 1.0.1.4] centreX/centreZ used to be read here, but both are
                -- locals of the open-pit blocks further up and are long out of scope
                -- by this point — they resolved to nil GLOBALS. getSurfaceWorldY's
                -- nil-coordinate guard then returned -math.huge every frame, so the
                -- setDistance/setVisibility below never ran and the stream length was
                -- never updated. Take the XZ from the node this line already reads.
                local nozzleX, nozzleY, nozzleZ = getWorldTranslation(arm.centreNode)
                local surfY = SlurryNodeUtil.getSurfaceWorldY(foundSource, nozzleX, nozzleZ)
                if surfY ~= -math.huge then
                    local dist = math.abs(nozzleY - surfY)
                    local pipeEffect = armEffects[1]
                    if pipeEffect ~= nil and pipeEffect.setDistance ~= nil then
                        pipeEffect:setDistance(dist)
                        setVisibility(pipeEffect.node, dist > 0.05)
                    end
                end
            end
        else
            if arm.effectPlaying then g_effectManager:stopEffects(armEffects) arm.effectPlaying = false end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Flow tick
-- ---------------------------------------------------------------------------
function SlurryPipeManager:tickFlow(session, dt)
    local vehicle = session.vehicle
    local state   = self:getVehicleState(vehicle)
    if state == nil then return end

    -- [SPS 1.0.2.0] attachedCouplers (dribble bar): the bar's couplers are extra couplers of the tanker it is hitched to.
    -- The session still reads the bar's coupling entries / pipes (resolveExternalSource(vehicle)), but the pump, direction,
    -- pressure and tank are the TANKER's. No tanker hitched = nothing to pump with.
    local couplerHost = self:getCouplerHost(vehicle)
    local hostEntry0  = self:getVehicleEntry(vehicle)
    local usesHost    = hostEntry0 ~= nil and hostEntry0.attachedCouplers == true
    if usesHost then
        if couplerHost == nil then return end
        state = self:getVehicleState(couplerHost)
        if state == nil then return end
        session.tankVehicle = couplerHost
        session.vehicleFillUnit = self:getCouplerHostFillUnit(couplerHost)
    end
    local pressureVehicle = usesHost and couplerHost or vehicle

    -- -----------------------------------------------------------------------
    -- [SPS FM 1.0.1.7] Front-mount tank side. Revalidated EVERY tick: the
    -- receiver is derived from live hose state and can vanish mid-session
    -- (detach) — flow must stop instantly while the pump keeps running.
    -- tankVehicle is the vehicle whose fill unit the session reads/writes;
    -- for everything except a front mount it is the session vehicle itself.
    -- fmBail: channel-gated, change-deduped bail tracing for front-mount
    -- sessions ONLY — closes the "silent early return" observability hole.
    -- -----------------------------------------------------------------------
    local function fmBail(tag)
        if session.isFrontMount == true
           and SPSDebugConfig ~= nil and SPSDebugConfig.isOn("SPSM_FrontMount")
           and session._fmBail ~= tag then
            session._fmBail = tag
            print(string.format("[SPS FM] tickFlow bail: %s reason=%s",
                tostring(vehicle.configFileName), tostring(tag)))
        end
    end
    if session.isFrontMount == true then
        -- [SPS 1.0.1.8] Tank side is now a PRIORITY LIST (coupler targets
        -- first, receiver second), resolved fresh every tick by
        -- getFrontMountTankTargets. The receiver, when present, still seeds
        -- tankVehicle for the legacy paths (coupler->receiver mode, HUD);
        -- but a missing receiver no longer bails the session as long as an
        -- open, connected coupler target exists (pure pass-through: tractor
        -- with front mount only, bez pipe to a free-standing tanker/store).
        session.fmTargets = self:getFrontMountTankTargets(vehicle)
        local receiver, fmReason, fui = self:getFrontMountReceiver(vehicle)
        if receiver ~= nil and fui ~= nil then
            session.tankVehicle     = receiver
            session.vehicleFillUnit = fui
        else
            session.tankVehicle = nil
        end
        if session.fmTargets == nil or #session.fmTargets == 0 then
            fmBail("no_targets:" .. tostring(fmReason))
            return
        end
    end
    local tankVehicle = session.tankVehicle or vehicle

    local pumpRunning
    local pumpVehicle = usesHost and couplerHost or vehicle
    if self:isVehicleSelfPowered(pumpVehicle) then
        pumpRunning = state.pumpRunning == true
    else
        pumpRunning = pumpVehicle.getIsTurnedOn ~= nil and pumpVehicle:getIsTurnedOn() or false
    end

    -- Conduit pump: direct source-to-source transfer, no vehicle fill unit involved
    -- [SPS 1.0.1.8] Pump mixer (tower mixer): same transfer, but the source is the store its agitator tip is submerged
    -- in and the destination is whatever is plugged into its active coupler; pull-out only (see _pumpMixerEndpoints).
    local pumpMixerEntry = self:getVehicleEntry(vehicle)
    local isPumpMixer = pumpMixerEntry ~= nil and pumpMixerEntry.pumpMixer == true
    if self:isVehicleConduit(vehicle) or isPumpMixer then
        if isPumpMixer then
            -- [SPS 1.0.1.8] Pump mixer valve: the valve button (state.valveOpen, SPSPumpMixerControl). A HYDRAULIC coupler
            -- has no valve of its own - it IS the cab valve; its valveOpen flag is only the partner's valve mirrored onto
            -- it (applyValveState), so counting it let the tanker's open valve override a closed mixer valve (William
            -- 2026-10-22). Only a MANUAL coupler's own valve counts here.
            local valveOpen = state.valveOpen == true
            if not valveOpen then
                for _, c in ipairs(pumpMixerEntry.couplingEntries or {}) do
                    if c.isConnected and c.valveOpen and c.valveType == SPS_VALVE_TYPE_MANUAL then valveOpen = true break end
                end
            end
            local function pmTrace(tag)
                if SPSDebugConfig ~= nil and SPSDebugConfig.isOn("SPSM_Flow") and session._pmBail ~= tag then
                    session._pmBail = tag
                    print(string.format("[SPS PUMPMIX] %s: %s", tostring(vehicle.configFileName), tag))
                end
            end
            if not valveOpen then pmTrace("valve closed") return end
            if not pumpRunning then pmTrace("blades off (turn the mixer on)") return end
        else
            if not state.valveOpen then return end
            if not pumpRunning then return end
        end
        local srcEntry, dstEntry
        if isPumpMixer then
            srcEntry, dstEntry = self:_pumpMixerEndpoints(pumpMixerEntry, session)
            if srcEntry == nil or dstEntry == nil then return end
        else
        local c1, c2
        for _, vEntry in ipairs(self.registeredVehicles) do
            if vEntry.vehicle == vehicle then
                for _, c in ipairs(vEntry.couplingEntries) do
                    if     c.id == 1 then c1 = c
                    elseif c.id == 2 then c2 = c end
                end
                break
            end
        end
        if c1 == nil or c2 == nil or not c1.isConnected or not c2.isConnected then return end

        -- Stop flow if the near-end bez pipe has been physically removed on either side.
        -- For vehicle-anchored chains the near-end bez is chainStartCoupling on segment 1.
        local function chainIntact(pumpCoupling)
            local partner = pumpCoupling.connectedPartnerCoupling
            if partner == nil or not partner.isChainTerminus then return true end
            local chain = partner.chain
            if chain == nil then return true end
            local anchor = chain.anchorCoupling
            if anchor == nil or anchor.placeable ~= nil then return true end
            local seg1 = chain.segments and chain.segments[1]
            if seg1 ~= nil and seg1.chainStartCoupling ~= nil then
                if not seg1.chainStartCoupling.isConnected then return false end
            end
            return true
        end
        if not chainIntact(c1) or not chainIntact(c2) then return end
        local srcCoupling = (state.direction == SPS_DIRECTION_DISCHARGE) and c1 or c2
        local dstCoupling = (state.direction == SPS_DIRECTION_DISCHARGE) and c2 or c1

        -- Check flowDirection on the real partner couplings (may be behind chain terminus)
        local function resolvePartnerFlowDirection(pumpCoupling)
            local partner = pumpCoupling.connectedPartnerCoupling
            if partner == nil then return nil end
            if partner.isChainTerminus and partner.chain ~= nil then
                partner = partner.chain.anchorCoupling
            end
            return partner and partner.flowDirection or nil
        end
        local srcPartnerDir = resolvePartnerFlowDirection(srcCoupling)
        local dstPartnerDir = resolvePartnerFlowDirection(dstCoupling)
        if srcPartnerDir == "DISCHARGE" then return end
        if dstPartnerDir == "FILL" then return end
        srcEntry = self:resolveSourceForCouplingPartner(srcCoupling)
        dstEntry = self:resolveSourceForCouplingPartner(dstCoupling)
        end
        if srcEntry == nil or dstEntry == nil then return end

        -- Resolve fillType from what the source actually holds (LIQUIDMANURE,
        -- DIGESTATE, etc.). If source is empty, nothing to transfer.
        local fillType = self:_resolveSourceFillType(srcEntry)
        if fillType == nil then return end

        -- Verify destination accepts this fillType (right category + free space).
        if not self:_destAcceptsFillType(dstEntry, fillType, vehicle) then
            if self:getStoreAccessCapacityOverride(dstEntry, fillType, vehicle) == 0 then
                self:warnStoreNoAccess(vehicle)
            end
            if not session._loggedTypeMismatch then
                session._loggedTypeMismatch = true
            end
            return
        end

        local sourceLevel = 0
        if srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or srcEntry.type == "FILL_UNIT_ONLY" then
            if srcEntry.vehicle ~= nil then
                sourceLevel = srcEntry.vehicle:getFillUnitFillLevel(srcEntry.fillUnitIndex) or 0
            end
        elseif srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
            if srcEntry.storage ~= nil then
                sourceLevel = srcEntry.storage:getFillLevel(fillType) or 0
                -- [SPS 1.0.1.8] Game rule: no drawing from a store the farm has no access to.
                if sourceLevel > 0 and not self:canFarmDrawFromStore(srcEntry, vehicle) then
                    self:warnStoreNoAccess(vehicle)
                    sourceLevel = 0
                end
            end
        end
        if sourceLevel <= 0 then return end
        local freeCapacity = 0
        if dstEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or dstEntry.type == "FILL_UNIT_ONLY" then
            if dstEntry.vehicle ~= nil then
                local cap   = dstEntry.vehicle:getFillUnitCapacity(dstEntry.fillUnitIndex) or 0
                local level = dstEntry.vehicle:getFillUnitFillLevel(dstEntry.fillUnitIndex) or 0
                freeCapacity = cap - level
            end
        elseif dstEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
            if dstEntry.storage ~= nil then
                -- [SPS 1.0.1.8] Farm access: a sale takes anything, no access takes nothing.
                freeCapacity = self:getStoreAccessCapacityOverride(dstEntry, fillType, vehicle)
                    or dstEntry.storage:getFreeCapacity(self:resolveStoreDepositFillType(dstEntry, fillType)) or 0
            end
        end
        if freeCapacity <= 0 then return end
        local rateBase = (state.direction == SPS_DIRECTION_DISCHARGE)
            and (session.baseEmptyLitersPerSecond or session.baseLitersPerSecond)
            or  (session.baseFillLitersPerSecond  or session.baseLitersPerSecond)
        local amount = math.min(rateBase * dt * 0.001, sourceLevel, freeCapacity)
        -- [SPS 1.0.1.5] Nothing to move (source empty or destination full) must
        -- return BEFORE the thickness gate below: the tooThick blinking warning
        -- sat after this min() but before any amount check, so a drained source
        -- could blink "add water" forever with zero litres in play.
        if amount <= 0 then return end
        -- Apply thickness slowdown based on what the SOURCE carries. A placeable
        -- store uses its apparent (DM) thickness; a tanker source uses the thickness
        -- it is carrying (state.thickness). Either way thick slurry slows the transfer
        -- and a jammed source (mult <= 0) stops it with the same warning.
        local mult = 1.0
        if srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
            mult = self:getFlowRateMultiplier(srcEntry)
        elseif (srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME
                or srcEntry.type == "FILL_UNIT_ONLY")
               and srcEntry.vehicle ~= nil then
            mult = self:thicknessToFlowMultiplier(self:getTankerThickness(srcEntry.vehicle))
        end
        if mult <= 0 then
            if self:_warningIsRelevant(vehicle) then
                g_currentMission:showBlinkingWarning(g_i18n:getText("warning_spsSlurryTooThick"), 2000)
            end
            return
        end
        amount = amount * mult
        if amount <= 0 then return end
        if SlurryPipeManager.DEBUG and session._lastConduitDir ~= state.direction then
            session._lastConduitDir = state.direction
            SlurryPipeManager.log("tickFlow[conduit]: %s dir=%s srcLevel=%.0f free=%.0f",
                tostring(vehicle.configFileName), tostring(state.direction), sourceLevel or 0, freeCapacity or 0)
        end
        -- [SPS 1.0.2.3] 2026-12-26 (GitHub issue 48) the pump moved the litres but not what they are: thickness and
        -- crust of the source go with them, as on a direct fill. Read BEFORE the draw. A tanker blends what arrives
        -- (applyFill*Blend); a store takes both from the delivering machine (addToSource: getTankerThickness /
        -- getTankerCrust of farmVehicle), so for the length of that call the pump "carries" what it is pumping.
        local srcThk, srcCrust = self:getSourceThickness(srcEntry), self:getSourceCrust(srcEntry)
        local dstTank = nil
        if (dstEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or dstEntry.type == "FILL_UNIT_ONLY")
        and dstEntry.vehicle ~= nil and dstEntry.fillUnitIndex ~= nil and dstEntry.vehicle.getFillUnitFillLevel ~= nil then
            dstTank = dstEntry.vehicle
        end
        local dstOld = dstTank ~= nil and (dstTank:getFillUnitFillLevel(dstEntry.fillUnitIndex) or 0) or 0
        self:removeFromSource(srcEntry, amount, fillType, vehicle)
        local pumpState = self:getVehicleState(vehicle)   -- the machine addToSource reads (not a coupler host's state)
        if pumpState ~= nil then
            local keptThk, keptCrust = pumpState.thickness, pumpState.crust
            pumpState.thickness, pumpState.crust = srcThk, srcCrust
            self:addToSource(dstEntry, amount, fillType, vehicle)
            pumpState.thickness, pumpState.crust = keptThk, keptCrust
        else
            self:addToSource(dstEntry, amount, fillType, vehicle)
        end
        if dstTank ~= nil then
            local added = (dstTank:getFillUnitFillLevel(dstEntry.fillUnitIndex) or 0) - dstOld
            if added > 0 then
                self:applyFillThicknessBlend(dstTank, dstOld, added, srcThk)
                self:applyFillCrustBlend(dstTank, dstOld, added, srcCrust)
            end
        end
        session.totalTransferred = (session.totalTransferred or 0) + amount
        return
    end

    local isArmActive     = self:connectionIsFillArm(vehicle)
    local hasCouplingFlow = self:hasActiveCouplingConnection(vehicle)

    if not isArmActive and not hasCouplingFlow then
        fmBail("no_arm_no_coupling")
        return
    end
    session._fmBail = nil

    -- [SPS FM 1.0.1.7] Fill type / content are TANK-side facts: read from
    -- tankVehicle (the receiver for a front mount, the vehicle itself otherwise).
    local fillType = tankVehicle:getFillUnitFillType(session.vehicleFillUnit)
    if fillType == nil or fillType == FillType.UNKNOWN then
        -- [SPS] Tank is empty (UNKNOWN fill type). Do NOT assume LIQUIDMANURE — that
        -- silently blocks loading DIGESTATE (or any other type) into an empty tanker,
        -- because transferFill/removeFromSource then read the source's level for the
        -- wrong fill type and see 0. Resolve from what the connected source actually
        -- holds when filling; only fall back to LIQUIDMANURE if that can't be resolved.
        local resolvedEmptyFillType = nil
        if state.direction == SPS_DIRECTION_FILL then
            local extSrcForType = self:resolveExternalSource(vehicle)
            if extSrcForType ~= nil then
                resolvedEmptyFillType = self:_resolveSourceFillType(extSrcForType)
            end
        end
        fillType = resolvedEmptyFillType or FillType.LIQUIDMANURE
        if SlurryPipeManager.DEBUG and session._lastEmptyFillTypeResolved ~= fillType then
            session._lastEmptyFillTypeResolved = fillType
            SlurryPipeManager.log("tickFlow: empty tank %s resolved fillType=%s (from source)",
                tostring(vehicle.configFileName), tostring(fillType))
        end
    end
    
    -- If connected to water source via arm, override fillType to WATER
    -- [SPS 1.0.1.8] ...and the same on the coupling path when a physical pipe lies free in the water
    -- (resolveExternalSource returns the type-3 water source there too). A tank already holding slurry
    -- then refuses WATER in addFillUnitFillLevel, which is the right outcome.
    if (isArmActive or hasCouplingFlow) and state.direction == SPS_DIRECTION_FILL then
        local extSrc = self:resolveExternalSource(vehicle)
        if extSrc ~= nil and extSrc.type == 3 then  -- SPSWaterPlaneManager.SOURCE_TYPE_WATER
            fillType = FillType.WATER
        end
    end

    local hasContent = (tankVehicle.getFillUnitFillLevel ~= nil
        and (tankVehicle:getFillUnitFillLevel(session.vehicleFillUnit) or 0) > 0)

    if isArmActive then
        -- Fill arm requires the cab hydraulic valve open. The effective flow is then
        -- resolved by the pressure model (resolveCouplingFlow): stored pressure/vacuum
        -- at/above minThreshold drives flow in its built direction, and a spent tank
        -- backflows out by gravity.
        if not state.valveOpen then
            fmBail("valve_closed")
            return
        end
        -- [SPS 1.0.1.8] Front mount: the whole arm session runs through the
        -- coupler-first cascade (SPSM_FrontMount.tickFrontMountArmCascade),
        -- which resolves its own flow direction, targets, rates, thickness
        -- and transfers. The legacy single-tank path below stays untouched
        -- for every other vehicle.
        if session.isFrontMount == true and session.fmTargets ~= nil then
            self:tickFrontMountArmCascade(session, state, pumpRunning, dt, fillType)
            return
        end
        local flowDir, scalar = self:resolveCouplingFlow(vehicle, state, pumpRunning, hasContent)
        if SlurryPipeManager.DEBUG and session._lastArmFlowDir ~= flowDir then
            session._lastArmFlowDir = flowDir
            SlurryPipeManager.log("tickFlow[arm]: %s flowDir=%s scalar=%.2f pump=%s",
                tostring(vehicle.configFileName), tostring(flowDir), scalar or 0, tostring(pumpRunning))
        end
        if flowDir == nil or scalar <= 0 then
            fmBail("no_flow_dir")
            return
        end
        session._fmBail = nil
        local rateBase = (flowDir == SPS_DIRECTION_FILL)
            and (session.baseFillLitersPerSecond or session.baseLitersPerSecond)
            or  (session.baseEmptyLitersPerSecond or session.baseLitersPerSecond)
        local rate = rateBase * dt * 0.001 * scalar
        rate = rate * self:getPipeLengthFalloff(vehicle)   -- 1.0 for a rigid arm
        if flowDir == SPS_DIRECTION_FILL then
            local extSrc = self:resolveExternalSource(vehicle)
            if extSrc ~= nil then
                local mult = self:getFlowRateMultiplier(extSrc)   -- source (store) thickness slows the suck
                if mult <= 0 then
                    if self:_warningIsRelevant(vehicle) then
                        g_currentMission:showBlinkingWarning(g_i18n:getText("warning_spsSlurryTooThick"), 2000)
                    end
                    return
                end
                rate = rate * mult
            end
            -- [SPS FM 1.0.1.7] Tank-side level reads and consistency blends on
            -- tankVehicle: the receiver's tank is what fills for a front mount.
            local oldLevel = tankVehicle:getFillUnitFillLevel(session.vehicleFillUnit) or 0
            self:transferFill(vehicle, session, rate, fillType)
            -- Inherit the source's thickness into the tank for whatever was added.
            local added = (tankVehicle:getFillUnitFillLevel(session.vehicleFillUnit) or 0) - oldLevel
            if added > 0 then
                self:applyFillThicknessBlend(tankVehicle, oldLevel, added, self:getSourceThickness(extSrc))
                self:applyFillCrustBlend(tankVehicle, oldLevel, added, self:getSourceCrust(extSrc))
            end
        else
            rate = rate * self:getTankerThicknessMultiplier(tankVehicle)   -- carried thickness slows the push-out
            rate = rate * self:getGroundLeakRateFactor(vehicle, session)   -- [SPS 1.0.2.0] restricted leak onto the ground
            self:transferDischarge(vehicle, session, rate, fillType)
        end
    else
        -- Pipe coupling. Resolve the effective flow from the pressure model first
        -- (stored pressure/vacuum at/above minThreshold drives flow in its built
        -- direction; a spent tank backflows out by gravity), then honour any partner
        -- coupling flow-direction restriction against that EFFECTIVE direction.
        local flowDir, scalar = self:resolveCouplingFlow(pressureVehicle, state, pumpRunning, hasContent)
        if SlurryPipeManager.DEBUG and session._lastCplFlowDir ~= flowDir then
            session._lastCplFlowDir = flowDir
            SlurryPipeManager.log("tickFlow[coupling]: %s flowDir=%s scalar=%.2f pump=%s",
                tostring(vehicle.configFileName), tostring(flowDir), scalar or 0, tostring(pumpRunning))
        end
        if flowDir == nil or scalar <= 0 then
            -- [SPS 1.0.1.8] Pump OFF and nothing driving the flow: WATER drawn from a lake / water course runs
            -- back into it by gravity through an open MANUAL coupler valve (William 2026-10-20). Both systems.
            if not pumpRunning then self:tickWaterGravityReturn(vehicle, session, dt, fillType) end
            return
        end

        for _, vEntry in ipairs(self.registeredVehicles) do
            if vEntry.vehicle == vehicle then
                for _, c in ipairs(vEntry.couplingEntries) do
                    if c.isConnected and c.connectedPartnerCoupling ~= nil then
                        -- Direct partner or chain terminus partner
                        local partner = c.connectedPartnerCoupling
                        local effectivePartner = partner
                        if partner.isChainTerminus and partner.chain ~= nil then
                            effectivePartner = partner.chain.anchorCoupling or partner
                        end
                        local partnerDir = effectivePartner.flowDirection
                        if partnerDir ~= nil and partnerDir ~= "BOTH" then
                            if partnerDir == "DISCHARGE" and flowDir == SPS_DIRECTION_FILL then
                                return
                            elseif partnerDir == "FILL" and flowDir == SPS_DIRECTION_DISCHARGE then
                                return
                            end
                        end
                    end
                end
                break
            end
        end

        local rateBase = (flowDir == SPS_DIRECTION_FILL)
            and (session.baseFillLitersPerSecond or session.baseLitersPerSecond)
            or  (session.baseEmptyLitersPerSecond or session.baseLitersPerSecond)
        local rate = rateBase * dt * 0.001 * scalar
        rate = rate * self:getPipeLengthFalloff(vehicle)   -- strap pipe stretch falloff
        if flowDir == SPS_DIRECTION_FILL then
            local extSrc = self:resolveExternalSource(vehicle)
            -- [SPS 1.0.0.9.26] Buying-station source: handled whole here and
            -- returned BEFORE the store thickness/crust helpers below, which
            -- only know FILL_VOLUME / STORAGE_PLANE sources. The vanilla
            -- BuyingStation does fill + per-litre charge + money HUD in one
            -- server call — see transferFillFromBuyingStation.
            if extSrc ~= nil and extSrc.type == SPS_SOURCE_TYPE_BUYING_STATION then
                self:transferFillFromBuyingStation(vehicle, session, rate, fillType, extSrc)
                return
            end
            if extSrc ~= nil then
                local mult = self:getFlowRateMultiplier(extSrc)   -- source (store) thickness slows the suck
                if mult <= 0 then
                    if self:_warningIsRelevant(vehicle) then
                        g_currentMission:showBlinkingWarning(g_i18n:getText("warning_spsSlurryTooThick"), 2000)
                    end
                    return
                end
                rate = rate * mult
            end
            -- [SPS FM 1.0.1.7] Tank-side level reads and consistency blends on
            -- tankVehicle: the receiver's tank is what fills for a front mount.
            local oldLevel = tankVehicle:getFillUnitFillLevel(session.vehicleFillUnit) or 0
            self:transferFill(vehicle, session, rate, fillType)
            local added = (tankVehicle:getFillUnitFillLevel(session.vehicleFillUnit) or 0) - oldLevel
            if added > 0 then
                self:applyFillThicknessBlend(tankVehicle, oldLevel, added, self:getSourceThickness(extSrc))
                self:applyFillCrustBlend(tankVehicle, oldLevel, added, self:getSourceCrust(extSrc))
            end
        else
            rate = rate * self:getTankerThicknessMultiplier(tankVehicle)   -- carried thickness slows the push-out
            rate = rate * self:getGroundLeakRateFactor(vehicle, session)   -- [SPS 1.0.2.0] restricted leak onto the ground
            self:transferDischarge(vehicle, session, rate, fillType)
        end
    end
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.1.8] WATER GRAVITY RETURN (William 2026-10-20): "a manual valve on any tanker will have gravity in
-- both modes, original and physical" - the water level of a lake / drawn course is known, so with the pump OFF a
-- tanker holding WATER whose pipe end lies in that water drains back into it as long as its liquid surface sits
-- above the water surface. Water only (a slurry-filled tanker never empties itself into a lake because the pump
-- stopped). Independent of pumpType: the vacuum tankers' stored-pressure backflow (resolveCouplingFlow) runs
-- first and this only takes over once that resolver returns nothing. Rate = empty rate x gravityFlowScalar,
-- tapered over the same head band as the level equalisation, stopping inside its dead band.
-- Reaches the water through the same resolver the fill uses (resolveExternalSource -> type 3): the physical
-- pipe's free end (physFreeEndWaterPlane) or the original strap pipe's free end, both behind an open coupler
-- valve. Server only (tickFlow is server only).
-- ---------------------------------------------------------------------------
function SlurryPipeManager:tickWaterGravityReturn(vehicle, session, dt, fillType)
    if fillType ~= FillType.WATER then return end
    local tank = session.tankVehicle or vehicle
    if tank == nil or tank.getFillUnitFillLevel == nil then return end
    if (tank:getFillUnitFillLevel(session.vehicleFillUnit) or 0) <= 0 then return end
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil then return end
    local manualOpen = false
    for _, c in ipairs(entry.couplingEntries or {}) do
        if c.valveOpen and c.valveType == SPS_VALVE_TYPE_MANUAL then manualOpen = true break end
    end
    if not manualOpen then return end
    local ext = self:resolveExternalSource(vehicle)
    if ext == nil or ext.type ~= 3 or ext.waterPlane == nil or ext.waterPlane.waterY == nil then return end
    local surfaceY = self:_equaliseSurfaceWorldY(vehicle, self:resolveVehicleSource(vehicle))
    if surfaceY == nil then return end
    local head = surfaceY - ext.waterPlane.waterY
    local active = head > SlurryPipeManager.EQUALISE_HEAD_DEADBAND
    if SlurryPipeManager.DEBUG and session._waterReturnActive ~= active then
        session._waterReturnActive = active
        SlurryPipeManager.log("tickFlow[waterReturn]: %s %s (tank surface %.2f, water %.2f, head %.2f m)",
            tostring(vehicle.configFileName), active and "draining back into the water" or "level - stopped",
            surfaceY, ext.waterPlane.waterY, head)
    end
    if not active then return end
    local taper = math.min(1.0, head / SlurryPipeManager.EQUALISE_TAPER_HEAD)
    local g = (entry.pressure ~= nil and entry.pressure.gravityFlowScalar) or SlurryPipeManager.DEFAULT_GRAVITY_FLOW_SCALAR
    local rate = (session.baseEmptyLitersPerSecond or session.baseLitersPerSecond or 0) * dt * 0.001 * g * taper
    if rate <= 0 then return end
    self:transferDischarge(vehicle, session, rate, fillType)
end

-- Flow falloff over the length of a connected strap pipe: full rate when the couplers
-- are close, dropping linearly to a floor as the live distance approaches maxPipeLength.
-- Returns 1.0 for a fill arm (rigid, no pipe) or when no connected coupling is found.
-- Direct coupling connections only; chain falloff (summed segments) is a later addition.
function SlurryPipeManager:getPipeLengthFalloff(vehicle)
    if not self:isFeatureEnabled("lengthFalloff") then return 1.0 end
    if self:connectionIsFillArm(vehicle) then return 1.0 end
    for _, vEntry in ipairs(self.registeredVehicles) do
        if vEntry.vehicle == vehicle then
            for _, c in ipairs(vEntry.couplingEntries) do
                if c.isConnected and c.valveOpen
                and c.mountNode ~= nil
                and c.connectedPartnerCoupling ~= nil
                and c.connectedPartnerCoupling.mountNode ~= nil then
                    local ax, ay, az = getWorldTranslation(c.mountNode)
                    local bx, by, bz = getWorldTranslation(c.connectedPartnerCoupling.mountNode)
                    local dist   = MathUtil.vector3Length(ax - bx, ay - by, az - bz)
                    local maxLen = c.maxPipeLength or 6.0
                    if maxLen <= 0 then return 1.0 end
                    local floor = SlurryPipeManager.DEFAULT_LENGTH_FALLOFF_FLOOR
                    local frac  = math.min(1.0, math.max(0.0, dist / maxLen))
                    return math.max(floor, 1.0 - (1.0 - floor) * frac)
                end
            end
            break
        end
    end
    return 1.0
end

-- ---------------------------------------------------------------------------
-- Transfer functions (existing)
-- ---------------------------------------------------------------------------

-- Returns the fillType currently held by a sourceEntry, or nil if empty.
-- [SPS 1.0.0.9.19] Pumpable-liquid gate for UNRESTRICTED store fillType
-- resolution. Field report (UKStyle cow shed): a husbandry Storage is a
-- single multi-type object holding STRAW alongside LIQUIDMANURE. The
-- unrestricted first-non-zero pairs() walk below could therefore select
-- STRAW as the draw type — pairs() iteration order over a hash table is
-- machine/session dependent AND can flip mid-session when a deposit adds a
-- new fillType key (table rehash), which is why one player drained straw
-- (both gauges falling together as the order alternated) while the author
-- could not reproduce. Only these liquids may ever be selected by an
-- unrestricted walk; per-coupler restrictFillType (BGA) is unaffected.
function SlurryPipeManager:_isPumpableSourceFillType(ft)
    if ft == nil then return false end
    if self._pumpableSourceFillTypes == nil then
        self._pumpableSourceFillTypes = {
            [FillType.LIQUIDMANURE] = true,
            [FillType.DIGESTATE]    = true,
            [FillType.WATER]        = true,
        }
    end
    return self._pumpableSourceFillTypes[ft] == true
end

-- For vehicle fill units → reads the vehicle's runtime fill type.
-- For storage planes → walks the storage's fillType list and returns the
-- first type with level > 0 (multi-type storages are rare; in practice
-- one type at a time).
function SlurryPipeManager:_resolveSourceFillType(srcEntry)
    if srcEntry == nil then return nil end
    if srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or srcEntry.type == "FILL_UNIT_ONLY" then
        if srcEntry.vehicle == nil then return nil end
        local ft = srcEntry.vehicle:getFillUnitFillType(srcEntry.fillUnitIndex)
        if ft == nil or ft == FillType.UNKNOWN then return nil end
        local level = srcEntry.vehicle:getFillUnitFillLevel(srcEntry.fillUnitIndex) or 0
        if level <= 0 then return nil end
        return ft
    elseif srcEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        if srcEntry.storage == nil or srcEntry.storage.fillTypes == nil then return nil end
        -- [SPS] This draw is going through a specific coupler that declares its own
        -- fillType (e.g. BGA500's LIQUIDMANURE-only coupler). Only offer that exact
        -- type from the shared store — do not fall back to whatever else it holds.
        if srcEntry.restrictFillType ~= nil then
            local lvl = srcEntry.storage:getFillLevel(srcEntry.restrictFillType) or 0
            if lvl > 0 then return srcEntry.restrictFillType end
            return nil
        end
        -- [SPS 1.0.0.9.19] Unrestricted draw: prefer the fillPlane-declared type
        -- (srcEntry.fillType, set by SlurryNodeUtil.buildStoragePlaneSource from
        -- fillPlane#fillType — every shipped config declares it) before any walk,
        -- so a barn whose storage also holds STRAW deterministically offers
        -- LIQUIDMANURE. Deposit behaviour is untouched — water/digestate IN
        -- still convert via resolveStoreDepositFillType.
        local declared = srcEntry.fillType
        if declared ~= nil then
            local declaredLvl = srcEntry.storage:getFillLevel(declared) or 0
            if declaredLvl > 0 then return declared end
        end
        for ft, _ in pairs(srcEntry.storage.fillTypes) do
            local lvl = srcEntry.storage:getFillLevel(ft) or 0
            -- [SPS 1.0.0.9.19] Walk may only ever select a pumpable liquid.
            if lvl > 0 and self:_isPumpableSourceFillType(ft) then return ft end
        end
        return nil
    elseif srcEntry.type == SPS_SOURCE_TYPE_BUYING_STATION then
        -- [SPS 1.0.0.9.26] Infinite source, no level walk: offer the
        -- coupler-restricted type, else the config-declared type — provided the
        -- station actually sells it. [SPS 1.0.0.9.28] Sold set now includes
        -- SPS-extra types (e.g. WATER) via buyStationSellsFillType.
        local want = srcEntry.restrictFillType or srcEntry.fillType
        if want ~= nil and self:buyStationSellsFillType(srcEntry, want) then return want end
        return nil
    end
    return nil
end

-- Returns true if the destination entry can accept the given fillType right now
-- (has free capacity for that specific type).
function SlurryPipeManager:_destAcceptsFillType(dstEntry, fillType, farmVehicle)
    if dstEntry == nil or fillType == nil then return false end
    -- [SPS] This deposit is going through a specific coupler that declares its own
    -- fillType — reject anything else even if the shared store would otherwise take it.
    if dstEntry.restrictFillType ~= nil and fillType ~= dstEntry.restrictFillType then return false end
    if dstEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or dstEntry.type == "FILL_UNIT_ONLY" then
        if dstEntry.vehicle == nil then return false end
        if dstEntry.vehicle.getFillUnitAllowsFillType ~= nil then
            if not dstEntry.vehicle:getFillUnitAllowsFillType(dstEntry.fillUnitIndex, fillType) then return false end
        end
        local cap   = dstEntry.vehicle:getFillUnitCapacity(dstEntry.fillUnitIndex) or 0
        local level = dstEntry.vehicle:getFillUnitFillLevel(dstEntry.fillUnitIndex) or 0
        return (cap - level) > 0
    elseif dstEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        if dstEntry.storage == nil then return false end
        -- [SPS] A store converts an unsupported incoming type (e.g. WATER) to its
        -- content/native type on deposit (resolveStoreDepositFillType). Query free
        -- capacity for that RESOLVED deposit type, not the raw incoming type, so a
        -- water push through the conduit (PTO) pump is not falsely rejected here —
        -- mirrors the freeCapacity calc in tickFlow[conduit] and transferDischarge,
        -- which already convert before calling getFreeCapacity. Without this, a
        -- slurry store returns 0 free capacity for WATER and the conduit bails every
        -- tick, even though the fill-arm / bez-pipe paths accept water fine.
        -- [SPS 1.0.1.8] Farm access first: a sale takes anything, no access takes nothing.
        local override = self:getStoreAccessCapacityOverride(dstEntry, fillType, farmVehicle)
        if override ~= nil then return override > 0 end
        local depositType = self:resolveStoreDepositFillType(dstEntry, fillType)
        local free = dstEntry.storage:getFreeCapacity(depositType) or 0
        return free > 0
    elseif dstEntry.type == SPS_SOURCE_TYPE_BUYING_STATION then
        -- [SPS 1.0.0.9.26] FILL-only source — never accepts a deposit...
        -- [SPS 1.0.2.0] ...unless the config says the station BUYS this type (sellPriceScale / sellFillTypes).
        return dstEntry.sellScales ~= nil and dstEntry.sellScales[fillType] ~= nil
    elseif dstEntry.type == SPS_SOURCE_TYPE_GROUND_SPILL then
        if dstEntry.pourTarget ~= nil then   -- [SPS 1.0.2.3] water into a fill point: only while it has room
            local fid = farmVehicle ~= nil and farmVehicle.getOwnerFarmId ~= nil and farmVehicle:getOwnerFarmId() or nil
            return fillType == FillType.WATER and self:pourTargetFree(dstEntry.pourTarget, fid) > 0
        end
        return true   -- [SPS 1.0.2.0] leak onto the ground
    end
    return false
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.0] COVER BYPASS (William 2026-11-02: a tanker with a top hatch should fill / empty through a pipe
-- coupling with the hatch shut; only overloading from a boom tanker should need it open).
-- Engine: Cover overrides getFillUnitSupportsToolType (Cover.lua:282-301) and refuses the blocked tool types while
-- its cover is closed; the default blocked list is "dischargeable bale trigger pallet", and every SPS transfer uses
-- ToolType.TRIGGER, so addFillUnitFillLevel (FillUnit.lua:1177) returned 0 for fill AND discharge on a covered
-- tanker (changelog 2026-08-25, abbey2000r). Fix: the tank's instance gets a getFillUnitSupportsToolType wrapper
-- that, ONLY while _spsCoverBypass is raised around an SPS transfer, answers with the plain FillUnit check (the fill
-- unit's own supportedToolTypes), skipping the cover. Vanilla fill triggers (overloading) never raise the flag, so
-- they still need the hatch open. Installed lazily on first use, once per vehicle.
-- ---------------------------------------------------------------------------
function SlurryPipeManager.installCoverBypass(tank)
    if tank == nil or tank._spsCoverBypassInstalled or tank.spec_cover == nil then return end
    if tank.getFillUnitSupportsToolType == nil or FillUnit == nil or FillUnit.getFillUnitSupportsToolType == nil then return end
    tank.getFillUnitSupportsToolType = Utils.overwrittenFunction(tank.getFillUnitSupportsToolType,
        function(self, superFunc, fillUnitIndex, toolType)
            if self._spsCoverBypass == true then
                return FillUnit.getFillUnitSupportsToolType(self, fillUnitIndex, toolType)
            end
            return superFunc(self, fillUnitIndex, toolType)
        end)
    tank._spsCoverBypassInstalled = true
    SlurryPipeManager.log("installCoverBypass: %s (covered tanker) fills / empties through SPS couplings with the hatch shut",
        tostring(tank.configFileName))
end

-- Raises the bypass on `tank`, calls fn(), lowers it again. Returns fn's result.
function SlurryPipeManager.withCoverBypass(tank, fn)
    if tank == nil or tank.spec_cover == nil then return fn() end
    SlurryPipeManager.installCoverBypass(tank)
    tank._spsCoverBypass = true
    local result = fn()
    tank._spsCoverBypass = nil
    return result
end

function SlurryPipeManager:transferFill(vehicle, session, delta, fillType)
    local extSource = self:resolveExternalSource(vehicle)
    if extSource == nil then return end

    -- [SPS 1.0.0.9.26] Buying-station source routed to its own transfer path
    -- (defensive — tickFlow already branches before reaching here; any other
    -- caller resolving a buy-station source gets the correct paid fill too).
    if extSource.type == SPS_SOURCE_TYPE_BUYING_STATION then
        self:transferFillFromBuyingStation(vehicle, session, delta, fillType, extSource)
        return
    end
    
    -- Force fillType to WATER when filling from water source
    if extSource.type == 3 then
        fillType = FillType.WATER
        -- [SPS 2026-11-11] a physical pipe draws water only through a cage (drawOk false = none fitted / not under the surface)
        if extSource.drawOk == false then
            if extSource.cageMissing then self:noteCageMissing() end
            return
        end
    end

    local sourceLevel = 0
    if extSource.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or extSource.type == "FILL_UNIT_ONLY" then
        if extSource.vehicle ~= nil then
            sourceLevel = extSource.vehicle:getFillUnitFillLevel(extSource.fillUnitIndex) or 0
        end
    elseif extSource.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        if extSource.storage ~= nil then
            -- [SPS] Honour a per-coupler fillType restriction: this draw is going
            -- through a coupler that only permits its declared type. Force that type
            -- so the store level is read for it (and it is what gets added), no matter
            -- what the tanker previously held. A wrong-type load is then blocked
            -- naturally: if the store holds none of the restricted type, sourceLevel is
            -- 0 and nothing transfers; if the tank already holds a different type,
            -- addFillUnitFillLevel rejects the mismatched add. Mirrors the sprayer
            -- side (tickSprayerFlow). Untagged couplers (restrictFillType nil) are
            -- unchanged.
            if extSource.restrictFillType ~= nil then
                fillType = extSource.restrictFillType
            end
            sourceLevel = extSource.storage:getFillLevel(fillType) or 0
            -- [SPS 1.0.1.8] Game rule: no drawing from a store the farm has no access to.
            if sourceLevel > 0 and not self:canFarmDrawFromStore(extSource, vehicle) then
                self:warnStoreNoAccess(vehicle)
                sourceLevel = 0
            end
        end
    elseif extSource.type == 3 then  -- Water source (infinite)
        sourceLevel = 999999  -- Infinite water source
    end

    if sourceLevel <= 0 then return end

    delta = math.min(delta, sourceLevel)

    -- [SPS FM 1.0.1.7] The add lands on the session's tank vehicle: the
    -- hose-connected receiver for a front mount, the session vehicle otherwise.
    -- The external (arm/pipe) side above stays resolved against `vehicle`.
    local tank = session.tankVehicle or vehicle
    -- [SPS CHEM 2026-11-07 part 3] the source's mix strength rides along into the tank's books
    if SPSChemMix ~= nil then SPSChemMix.ctx = SPSChemMix.ctxOfEntry(extSource, fillType) end
    local applied = SlurryPipeManager.withCoverBypass(tank, function()
        return tank:addFillUnitFillLevel(tank:getOwnerFarmId(), session.vehicleFillUnit, delta, fillType, ToolType.TRIGGER, nil)
    end)
    if SPSChemMix ~= nil then SPSChemMix.ctx = nil end
    if applied <= 0 then return end
    if SPSFillSound ~= nil then SPSFillSound.mark(tank, true) end   -- [SPS 2026-11-06] fill / pipe sounds
    self:removeFromSource(extSource, applied, fillType, vehicle)
end

function SlurryPipeManager:transferDischarge(vehicle, session, delta, fillType)
    local extDest = self:resolveExternalSource(vehicle, true)   -- [SPS 1.0.2.0] outflow: an end over a pit takes it
    if extDest == nil then return end

    -- [SPS] Honour a per-coupler fillType restriction on discharge: a coupler that
    -- declares its own type only accepts that exact type. If the tanker is pushing a
    -- different fillType, deny the transfer (mirrors the sprayer side's held-type
    -- check in tickSprayerFlow). Untagged couplers (restrictFillType nil) are
    -- unchanged. Water is exempt (a store converts incoming water to its content type
    -- via resolveStoreDepositFillType, so a water push is never a wrong-type deposit).
    if extDest.restrictFillType ~= nil
    and fillType ~= extDest.restrictFillType
    and fillType ~= FillType.WATER then
        if not session._loggedDischargeFillTypeBlock then
            session._loggedDischargeFillTypeBlock = true
            SlurryPipeManager.log("transferDischarge: coupler only permits fillType=%s; tanker holds fillType=%s — discharge denied",
                tostring(extDest.restrictFillType), tostring(fillType))
        end
        return
    end
    session._loggedDischargeFillTypeBlock = nil

    local freeCapacity = 0
    if extDest.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or extDest.type == "FILL_UNIT_ONLY" then
        if extDest.vehicle ~= nil then
            local cap   = extDest.vehicle:getFillUnitCapacity(extDest.fillUnitIndex) or 0
            local level = extDest.vehicle:getFillUnitFillLevel(extDest.fillUnitIndex) or 0
            freeCapacity = cap - level
        end
    elseif extDest.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        if extDest.storage ~= nil then
            -- [SPS 1.0.1.8] Farm access: a sale takes anything, no access takes nothing.
            local override = self:getStoreAccessCapacityOverride(extDest, fillType, vehicle)
            if override == 0 then self:warnStoreNoAccess(vehicle) end
            freeCapacity = override
                or extDest.storage:getFreeCapacity(self:resolveStoreDepositFillType(extDest, fillType)) or 0
        end
    elseif extDest.type == 3 then  -- Water source (infinite capacity)
        freeCapacity = 999999  -- Infinite capacity
    elseif extDest.type == SPS_SOURCE_TYPE_GROUND_SPILL then
        freeCapacity = 999999  -- [SPS 1.0.2.0] the ground takes everything (leak)
        if extDest.pourTarget ~= nil then   -- [SPS 1.0.2.3] a fill point takes water until it is full
            freeCapacity = (fillType == FillType.WATER)
                and self:pourTargetFree(extDest.pourTarget, vehicle.getOwnerFarmId ~= nil and vehicle:getOwnerFarmId() or nil) or 0
        end
    elseif extDest.type == SPS_SOURCE_TYPE_BUYING_STATION then
        -- [SPS 1.0.2.0] a buying station that also BUYS the farm's slurry (<buyingStation sellPriceScale=...>)
        -- takes everything of a type it pays for; otherwise it stays FILL-only (0)
        if extDest.sellScales ~= nil and extDest.sellScales[fillType] ~= nil then freeCapacity = 999999 end
    end

    if freeCapacity <= 0 then return end

    delta = math.min(delta, freeCapacity)

    -- [SPS FM 1.0.1.7] The draw comes from the session's tank vehicle: the
    -- hose-connected receiver for a front mount, the session vehicle otherwise.
    -- The external (arm/pipe) side above stays resolved against `vehicle`.
    local tank = session.tankVehicle or vehicle
    -- [SPS CHEM 2026-11-07 part 3] the tank's mix strength (or its rinse water's residue) rides along to the receiver
    local chemCtx = SPSChemMix ~= nil and SPSChemMix.ctxOfVehicle(tank, session.vehicleFillUnit, fillType) or nil
    local applied = SlurryPipeManager.withCoverBypass(tank, function()
        return tank:addFillUnitFillLevel(tank:getOwnerFarmId(), session.vehicleFillUnit, -delta, fillType, ToolType.TRIGGER, nil)
    end)
    if applied >= 0 then return end
    -- [SPS 2026-11-06] fill / pipe sounds. The discharge (pump) sound only while the session's pump runs: a gravity
    -- empty or a leak (pump off) moves slurry silently.
    -- (attachedCouplers: a dribble bar's coupler runs on the tanker's pump - getCouplerHost)
    if SPSFillSound ~= nil then SPSFillSound.mark(tank, false, self:_isPumpOn(self:getCouplerHost(vehicle) or vehicle)) end
    -- [SPS 1.0.2.0] trace WHERE a discharge lands, once per session and destination (a store deposit printed nothing and
    -- the leak line prints once per vehicle, so a pour into a pit and one onto the concrete looked the same in the log)
    if SPSDebugConfig ~= nil and SPSDebugConfig.isOn("SPSM_Flow") then
        local dst
        if extDest.type == SPS_SOURCE_TYPE_GROUND_SPILL then dst = "the GROUND (leak)"
        elseif extDest.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then dst = "STORE " .. tostring(extDest.debugLabel)
        elseif extDest.type == 3 then dst = "WATER"
        elseif extDest.vehicle ~= nil then dst = "VEHICLE " .. tostring(extDest.vehicle.configFileName)
        else dst = tostring(extDest.type) end
        if session._dstTrace ~= dst then
            session._dstTrace = dst
            print(string.format("[SPS FLOW] discharge %s -> %s", tostring(vehicle and vehicle.configFileName), dst))
        end
    end
    if SPSChemMix ~= nil then SPSChemMix.ctx = chemCtx end
    self:addToSource(extDest, math.abs(applied), fillType, vehicle)
    if SPSChemMix ~= nil then SPSChemMix.ctx = nil end
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.0.9.26] Buying-station fill
-- ---------------------------------------------------------------------------
-- Fill a tanker from a buying-station placeable (vanilla placeable type
-- "buyingStation" — PlaceableBuyingStation.lua / BuyingStation.lua, verified
-- source). The station is an infinite PAID source:
-- BuyingStation:addFillLevelToFillableObject performs the whole purchase
-- server-side — farm money gate (getMoney > 0), addFillUnitFillLevel, the
-- per-litre charge at getEffectiveFillTypePrice (priceScale x
-- fillType.pricePerLiter x economy multiplier) via g_currentMission:addMoney,
-- and the delayed money-change HUD. SPS reimplements NONE of it.
--   * Rate is the tanker's own SPS fill LPS (already pressure-scaled and
--     pipe-length-faded by the tickFlow caller); the station's own
--     fillLitersPerSecond is deliberately ignored.
--   * No source decrement exists (infinite supply) — removeFromSource has a
--     matching no-op branch.
--   * applied <= 0 means the farm is broke or the fill unit rejected the add:
--     treated as stalled flow (pump stays on), same as a drained store.
--   * Server-only by construction: tickFlow sits behind the g_server guard in
--     SlurryPipeManager:update, matching LoadTrigger:update's isServer gate
--     around the same vanilla call.
function SlurryPipeManager:transferFillFromBuyingStation(vehicle, session, delta, fillType, extSource)
    if delta == nil or delta <= 0 then return end
    local station = extSource ~= nil and extSource.station or nil
    if station == nil then return end
    -- Per-coupler fillType restriction wins (separate LIQUIDMANURE / DIGESTATE
    -- couplers on one station); an empty tanker falls back to the
    -- config-declared station type. A part-full tanker keeps its held type.
    if extSource.restrictFillType ~= nil then
        fillType = extSource.restrictFillType
    elseif fillType == nil or fillType == FillType.UNKNOWN then
        fillType = extSource.fillType
    end
    -- The station must actually sell this type: vanilla-provided
    -- (BuyingStation.providedFillTypes) or SPS-extra (bundled config).
    local sold, isExtra = self:buyStationSellsFillType(extSource, fillType)
    if fillType == nil or not sold then
        if not session._loggedBuyStationTypeBlock then
            session._loggedBuyStationTypeBlock = true
            SlurryPipeManager.log("transferFillFromBuyingStation: station does not provide fillType=%s — fill denied",
                tostring(fillType))
        end
        return
    end
    session._loggedBuyStationTypeBlock = nil
    -- [SPS FM 1.0.1.7] Purchases land on the session's tank vehicle: the
    -- hose-connected receiver for a front mount, the session vehicle otherwise.
    -- The receiver's farm pays, matching whose tank fills.
    local tank = session.tankVehicle or vehicle
    local oldLevel = tank:getFillUnitFillLevel(session.vehicleFillUnit) or 0
    local applied
    if isExtra then
        -- [SPS 1.0.0.9.28] SPS-side purchase for a type the vanilla station does
        -- NOT declare (its getEffectiveFillTypePrice would index a nil
        -- priceScale — verified source — so the vanilla call must not be used).
        -- Mirrors BuyingStation:addFillLevelToFillableObject byte-for-byte in
        -- behaviour: farm money gate (>0), fill, then charge at
        -- priceScale x fillType.pricePerLiter x EconomyManager.getPriceMultiplier
        -- via g_currentMission:addMoney with the station's own moneyChangeType.
        -- priceScale 0 in the config = free (no addMoney call).
        local farmId = tank:getOwnerFarmId()
        if not (0 < g_currentMission:getMoney(farmId)) then
            applied = 0
        else
            applied = SlurryPipeManager.withCoverBypass(tank, function()
                return tank:addFillUnitFillLevel(farmId, session.vehicleFillUnit,
                    delta, fillType, ToolType.TRIGGER, nil)
            end)
            if applied ~= nil and applied > 0 then
                local scale        = extSource.extraPriceScales[fillType] or 1.0
                local fillTypeDesc = g_fillTypeManager:getFillTypeByIndex(fillType)
                local pricePerLiter = scale * (fillTypeDesc ~= nil and fillTypeDesc.pricePerLiter or 0)
                    * EconomyManager.getPriceMultiplier(fillType)
                local price = pricePerLiter * applied
                if price > 0 and extSource.station ~= nil then
                    g_currentMission:addMoney(-price, farmId, extSource.station.moneyChangeType, true)
                end
            end
        end
    else
        applied = SlurryPipeManager.withCoverBypass(tank, function()
            return station:addFillLevelToFillableObject(tank, session.vehicleFillUnit,
                fillType, delta, nil, ToolType.TRIGGER)
        end)
    end
    if applied == nil or applied <= 0 then
        -- Farm out of money (vanilla gate) or fill unit refused — stalled flow.
        if SlurryPipeManager.DEBUG and session._lastBuyStationStall ~= true then
            session._lastBuyStationStall = true
            SlurryPipeManager.log("transferFillFromBuyingStation: %s applied=0 (no money or fill rejected)",
                tostring(vehicle.configFileName))
        end
        return
    end
    session._lastBuyStationStall = nil
    if SPSFillSound ~= nil then SPSFillSound.mark(tank, true) end   -- [SPS 2026-11-06] fill / pipe sounds
    -- Optional authored consistency for bought slurry: blends run ONLY when the
    -- bundled config declares values; undeclared leaves the tank's blended
    -- average untouched. [SPS 1.0.0.9.28] Exception: a WATER fill always blends
    -- thickness/crust toward 0 — water dilutes, mirroring the store-side rule
    -- ("water adds volume but no dry matter").
    if fillType == FillType.WATER then
        if self.applyFillThicknessBlend ~= nil then
            self:applyFillThicknessBlend(tank, oldLevel, applied, 0)
        end
        if self.applyFillCrustBlend ~= nil then
            self:applyFillCrustBlend(tank, oldLevel, applied, 0)
        end
    else
        if extSource.thickness ~= nil and self.applyFillThicknessBlend ~= nil then
            self:applyFillThicknessBlend(tank, oldLevel, applied, extSource.thickness)
        end
        if extSource.crust ~= nil and self.applyFillCrustBlend ~= nil then
            self:applyFillCrustBlend(tank, oldLevel, applied, extSource.crust)
        end
    end
    session.totalTransferred = (session.totalTransferred or 0) + applied
end

-- ---------------------------------------------------------------------------
-- Source resolution
-- ---------------------------------------------------------------------------
function SlurryPipeManager:resolveVehicleSource(vehicle)
    -- -----------------------------------------------------------------------
    -- [SPS FM 1.0.1.6] Front-mount pass-through substitution. A front mount
    -- (entry.frontMount ~= nil) never has a tank of its own — its capacity-0
    -- fill unit exists only to satisfy vanilla. Its tank-side endpoint is
    -- ALWAYS the hose-connected receiver resolved by SPSM_FrontMount
    -- (updateFrontMounts refreshes the cache every tick on all peers).
    --
    -- Every flow path — arm sessions, coupling sessions, equalise, chain
    -- resolution via resolveSourceForCouplingPartner — funnels through this
    -- function per evaluation, so this one substitution routes them all and a
    -- receiver detached mid-flow returns nil on the next evaluation: flow
    -- stops, pump keeps running (universal rule).
    --
    -- No receiver -> nil: pump on + valve open moves nothing because the
    -- liquid has nowhere to go. (Mode C, arm<->coupler bridging with no
    -- receiver, is a later phase and does not pass through here.)
    --
    -- A receiver that is itself a front mount is a config error, not a
    -- supported topology — refuse it rather than recurse.
    -- -----------------------------------------------------------------------
    do
        local fmEntry = self:getVehicleEntry(vehicle)
        if fmEntry ~= nil and fmEntry.frontMount ~= nil then
            local receiver = fmEntry.frontMount.receiver
            if receiver ~= nil and receiver ~= vehicle then
                local rEntry = self:getVehicleEntry(receiver)
                if rEntry ~= nil and rEntry.frontMount == nil then
                    return self:resolveVehicleSource(receiver)
                end
            end
            return nil
        end
    end

    -- [SPS 1.0.2.0] attachedCouplers: a pipe on the bar's coupler is a pipe on the tanker it is hitched to.
    do
        local acHost = self:getCouplerHost(vehicle)
        if acHost ~= nil and acHost ~= vehicle then return self:resolveVehicleSource(acHost) end
    end

    for _, entry in ipairs(self.registeredVehicles) do
        if entry.vehicle == vehicle then
            if entry.sourceEntry == nil then
                local fillUnitIndex = 1
                if #entry.armEntries > 0 then
                    fillUnitIndex = entry.armEntries[1].fillUnitIndex
                end

                local sourceEntry = nil

                if vehicle.spec_fillVolume ~= nil then
                    sourceEntry = SlurryNodeUtil.buildFillVolumeSource(vehicle, fillUnitIndex)
                end

                if sourceEntry == nil and vehicle.spec_fillUnit ~= nil and vehicle.addFillUnitFillLevel ~= nil then
                    local fillUnit = vehicle.spec_fillUnit.fillUnits ~= nil and vehicle.spec_fillUnit.fillUnits[fillUnitIndex] or nil
                    if fillUnit ~= nil then
                        sourceEntry = {
                            type          = "FILL_UNIT_ONLY",
                            vehicle       = vehicle,
                            fillUnitIndex = fillUnitIndex,
                        }
                    end
                end

                if sourceEntry ~= nil then
                    entry.sourceEntry = sourceEntry
                    if sourceEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME then
                        table.insert(self.sourceEntries, sourceEntry)
                    end
                else
                    if not entry.sourceResolvePrinted then
                        entry.sourceResolvePrinted = true
                    end
                end

                -- One-shot diagnostic: why FILL_VOLUME was or was not built. A tanker
                -- that resolves to FILL_UNIT_ONLY has no engine fill plane, so head
                -- equalisation cannot read a surface from it.
                if SlurryPipeManager.DEBUG and not entry._srcResolveLogged then
                    entry._srcResolveLogged = true
                    local spec = vehicle.spec_fillVolume
                    local nVol = (spec ~= nil and spec.volumes ~= nil) and #spec.volumes or -1
                    local nMap = 0
                    if spec ~= nil and spec.fillUnitFillVolumeMapping ~= nil then
                        for _ in pairs(spec.fillUnitFillVolumeMapping) do nMap = nMap + 1 end
                    end
                    SlurryPipeManager.log("resolveVehicleSource: %s fui=%d hasFillVolumeSpec=%s volumes=%d mappings=%d -> type=%s",
                        tostring(vehicle.configFileName), fillUnitIndex, tostring(spec ~= nil),
                        nVol, nMap, tostring(sourceEntry and sourceEntry.type))
                end
            end
            return entry.sourceEntry
        end
    end
    return nil
end

-- [SPS 1.0.2.0] Does this coupling carry a valve of its own (a handle or a panel control), or is its valveOpen only
-- a mirror of the far end? MANUAL = own handle; NONE + valveFromRearControl = the owner's rear-panel valve (TSA);
-- HYDRAULIC = the owner's cab valve (mirrors by design); plain NONE (store couplers, valve-less, chain termini) = none.
function SlurryPipeManager:couplingHasOwnValve(c)
    if c == nil then return false end
    if c.valveType == SPS_VALVE_TYPE_MANUAL then return true end
    if c.valveType == SPS_VALVE_TYPE_NONE and c.valveFromRearControl == true then return true end
    return false
end

-- [SPS 1.0.2.0] Is the far end of a connection open to flow? Both ends of a pipe gate it (William 2026-11-04).
-- MANUAL / rear-control NONE: that coupling's own valveOpen (its handle / panel sets it). HYDRAULIC: the owning
-- vehicle's cab valve, or the mirrored flag. Plain NONE, chain termini, nil: never block.
function SlurryPipeManager:couplingPartnerValveOpen(partner)
    if partner == nil then return true end
    -- [SPS 1.0.2.0] A PHYSICAL pipe ends in a chain terminus, not in the far tanker's coupling, and the terminus has no valve -
    -- so a tanker-to-tanker pipe used to flow with only ONE valve open (William 2026-11-05). Walk through the pipe to the
    -- coupling at the other end and gate on that one. Start terminus: the chain's last segment's coupling is bonded to the
    -- far coupling. End terminus: the far coupling is the chain's anchor. A store anchor / free end has no valve of its own
    -- (couplingHasOwnValve false) and never blocks.
    if partner.isChainTerminus then
        local chain = partner.chain
        if chain == nil then return true end
        local far = nil
        if partner.isChainStart then
            local last = chain.segments ~= nil and chain.segments[#chain.segments] or nil
            local farCoupling = last ~= nil and last.chainCoupling or nil
            far = farCoupling ~= nil and farCoupling.connectedPartnerCoupling or nil
        else
            far = chain.anchorCoupling
        end
        if far == nil or far.isChainTerminus then return true end
        return self:couplingPartnerValveOpen(far)
    end
    if self:couplingHasOwnValve(partner) then return partner.valveOpen == true end
    if partner.valveType == SPS_VALVE_TYPE_HYDRAULIC then
        local ownerV = self:_findCouplingOwner(partner)
        local st = ownerV ~= nil and self:getVehicleState(ownerV) or nil
        return (st ~= nil and st.valveOpen == true) or partner.valveOpen == true
    end
    return true
end

-- [SPS 1.0.2.0] Is this coupling open to the outside as a HOLE (the GROUND_SPILL rule below and the Phase B3 air rule in
-- SPSM_Pressure share this one definition): its own valveOpen, a valve-less plain NONE coupler (always open), or a
-- rear-panel NONE coupler (TSA) whose owner's cab valve is open. Pure extraction of the resolveExternalSource expression.
function SlurryPipeManager:couplingHoleValveOpen(entry, coupling)
    if coupling.valveOpen then return true end
    if coupling.valveType == SPS_VALVE_TYPE_NONE then
        if coupling.valveFromRearControl then
            return entry ~= nil and entry.state ~= nil and entry.state.valveOpen == true
        end
        return true
    end
    return false
end

-- [SPS 1.0.2.0] Strap-pipe free end in the water: the water plane under the far (free) coupling of the strap pipe on
-- `coupling`, or nil. Pure extraction of the resolveExternalSource block (the free end = whichever strap-pipe coupling
-- is NOT this vehicle's). Shared with the Phase B3 air rule (SPSM_Pressure couplingSucksAir).
function SlurryPipeManager:strapPipeFreeEndWaterPlane(vehicle, coupling)
    if coupling == nil or coupling.pipeId == nil or g_waterPlaneManager == nil then return nil end
    local pipeData = self.activePipes[coupling.pipeId]
    if pipeData == nil then return nil end
    -- Determine which end is the free end: if coupling A is from this vehicle, then B is the free end
    local aIsThisVehicle = false
    for _, vEntry in ipairs(self.registeredVehicles) do
        if vEntry.vehicle == vehicle then
            for _, vc in ipairs(vEntry.couplingEntries) do
                if vc == pipeData.couplingA then
                    aIsThisVehicle = true
                    break
                end
            end
            break
        end
    end
    local freeEndCoupling = aIsThisVehicle and pipeData.couplingB or pipeData.couplingA
    if freeEndCoupling == nil or freeEndCoupling.mountNode == nil or not entityExists(freeEndCoupling.mountNode) then
        return nil
    end
    local fx, _, fz = getWorldTranslation(freeEndCoupling.mountNode)
    return g_waterPlaneManager:findWaterPlaneAtPosition(fx, fz)
end

function SlurryPipeManager:resolveExternalSource(vehicle, outflow)   -- [SPS 1.0.2.0] outflow: see the store fill-plane block
    local entry = nil
    for _, e in ipairs(self.registeredVehicles) do if e.vehicle == vehicle then entry = e break end end
    if entry == nil then return nil end

    -- Fill arm path
    for _, arm in ipairs(entry.armEntries) do
        if arm.isConnected then
            if arm.connectedBootPort ~= nil then
                if arm.connectedBootPort.isChain and arm.connectedBootPort.chain ~= nil then
                    local chain  = arm.connectedBootPort.chain
                    local anchor = chain.anchorCoupling
                    -- Preferred: the anchor coupling's own sourceEntry.
                    if anchor ~= nil and anchor.sourceEntry ~= nil then
                        return anchor.sourceEntry
                    end
                    -- [SPS DS] Fallback: anchor.sourceEntry can be nil when a chain was
                    -- re-anchored onto a vehicle coupling whose source was not populated
                    -- at registration. Resolve from the anchor's OWNER the same way the
                    -- non-chain boot-port branch does, so a docking-station draw reaches
                    -- the anchored tanker's (or store's) tank regardless. resolveVehicleSource
                    -- rebuilds the fill-volume source on demand.
                    if anchor ~= nil then
                        local ownerVehicle, ownerPlaceable = self:_findCouplingOwner(anchor)
                        if ownerVehicle ~= nil then
                            local vsrc = self:resolveVehicleSource(ownerVehicle)
                            if vsrc ~= nil then return vsrc end
                        elseif ownerPlaceable ~= nil then
                            for _, pEntry in ipairs(self.registeredPlaceables) do
                                if pEntry.placeable == ownerPlaceable and pEntry.sourceEntry ~= nil then
                                    return pEntry.sourceEntry
                                end
                            end
                        end
                    end
                else
                    local portVehicle = arm.connectedBootPort.vehicle
                    local vsrc = self:resolveVehicleSource(portVehicle)
                    if vsrc ~= nil then return vsrc end
                    -- [SPS 1.0.1.8] Docking station: a CONDUIT vehicle with no tank of its own. The source is
                    -- whatever its pipe coupling is connected to (a store coupler through the physical pipe).
                    if portVehicle ~= nil and self:isVehicleConduit(portVehicle) then
                        local pEntry = self:getVehicleEntry(portVehicle)
                        if pEntry ~= nil and pEntry.couplingEntries ~= nil then
                            for _, cpl in ipairs(pEntry.couplingEntries) do
                                if cpl.isConnected then
                                    local far = self:resolveSourceForCouplingPartner(cpl)
                                    if far ~= nil then return far end
                                end
                            end
                        end
                    end
                    return nil
                end
            end
            if arm.connectedSource ~= nil then return arm.connectedSource end
        end
    end

    -- [SPS 1.0.2.0] An OPEN coupler with nothing on it (or a physical pipe lying free on the ground) is a hole in the
    -- tank: it wins over a pipe connected on another coupler (William 2026-11-04: pipe on the front coupler, rear
    -- coupler opened -> slurry must come out of the rear). "Pipe leakage" on -> a bottomless sink at that spot
    -- (transferDischarge pours, addToSource feeds the puddle; transferFill finds a 0 source level and does nothing).
    for _, coupling in ipairs(entry.couplingEntries) do
        local leakValveOpen = self:couplingHoleValveOpen(entry, coupling)   -- own valve / plain NONE / rear panel valve (TSA)
        if leakValveOpen and not coupling.isConnected and self.physFreeEndSpillPos ~= nil then   -- pipe or no pipe
            local sx, sy, sz = self:physFreeEndSpillPos(coupling)
            if sx ~= nil then
                return { type = SPS_SOURCE_TYPE_GROUND_SPILL, x = sx, y = sy, z = sz, coupling = coupling }
            end
            -- [SPS 1.0.2.3] 2026-12-26 water into a fill point (a trough): the same hole, but the litres go into
            -- the target (pourTarget) and it stops when the target is full. Works with "Pipe leakage" off.
            if self.physPourTarget ~= nil then
                local pt, px, py, pz = self:physPourTarget(coupling)
                if pt ~= nil then
                    return { type = SPS_SOURCE_TYPE_GROUND_SPILL, x = px, y = py, z = pz, coupling = coupling, pourTarget = pt }
                end
            end
        end
    end

    -- Coupling path (pipe connected and valve open at THIS end and at the far end - couplingPartnerValveOpen)
    for _, coupling in ipairs(entry.couplingEntries) do
        if coupling.isConnected and coupling.valveOpen and self:couplingPartnerValveOpen(coupling.connectedPartnerCoupling) then
            local partner = coupling.connectedPartnerCoupling
            if partner ~= nil and partner.isChainTerminus then
                if partner.isChainStart then
                    -- Vehicle-anchored chain: the near-end sourceEntry is the vehicle's own fill
                    -- volume — wrong for external source resolution. Traverse to the far end of
                    -- the chain and return whatever the last chainCoupling is connected to.
                    local chain = partner.chain
                    if chain ~= nil and #chain.segments > 0 then
                        local farCoupling = chain.segments[#chain.segments].chainCoupling
                        if farCoupling ~= nil then
                            -- Check if far end is connected to something
                            if farCoupling.connectedPartnerCoupling ~= nil then
                                local farPartner = farCoupling.connectedPartnerCoupling
                                for _, pEntry in ipairs(self.registeredPlaceables) do
                                    if pEntry.storeCouplings ~= nil then
                                        for _, sc in ipairs(pEntry.storeCouplings) do
                                            if sc == farPartner then return self:_restrictSourceToCoupling(pEntry.sourceEntry, sc) end
                                        end
                                    end
                                end
                                for _, vEntry in ipairs(self.registeredVehicles) do
                                    for _, vc in ipairs(vEntry.couplingEntries) do
                                        if vc == farPartner then
                                            return self:resolveVehicleSource(vEntry.vehicle)
                                        end
                                    end
                                end
                            else
                                -- Far end not connected to anything - check if it's in water
                                if farCoupling.mountNode ~= nil and entityExists(farCoupling.mountNode) then
                                    local fx, fy, fz = getWorldTranslation(farCoupling.mountNode)
                                    if g_waterPlaneManager ~= nil then
                                        local waterPlane = g_waterPlaneManager:findWaterPlaneAtPosition(fx, fz)
                                        if waterPlane ~= nil then
                                            return {
                                                type = 3,
                                                storage = waterPlane,
                                                waterPlane = waterPlane
                                            }
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
                if not partner.isChainStart and partner.chain ~= nil
                   and partner.chain.anchorCoupling ~= nil then
                    -- END terminus of a vehicle-anchored chain: the far end is the
                    -- chain's anchor coupling (what the START terminus is bonded to).
                    -- partner.sourceEntry is nil for a tanker-anchored chain's free
                    -- end, so without this the tanker bonded here (e.g. the pump-side
                    -- vac) resolves NO source/sink and cannot pump. Mirror of the
                    -- isChainStart walk above. Store-anchored chains resolve the same
                    -- store source they did via partner.sourceEntry, just one step
                    -- earlier.
                    local anchor = partner.chain.anchorCoupling
                    for _, pEntry in ipairs(self.registeredPlaceables) do
                        if pEntry.storeCouplings ~= nil then
                            for _, sc in ipairs(pEntry.storeCouplings) do
                                if sc == anchor then return self:_restrictSourceToCoupling(pEntry.sourceEntry, sc) end
                            end
                        end
                    end
                    for _, vEntry in ipairs(self.registeredVehicles) do
                        for _, vc in ipairs(vEntry.couplingEntries) do
                            if vc == anchor then
                                if partner._lastExtLog ~= "endvehicle" then
                                    partner._lastExtLog = "endvehicle"
                                    SlurryPipeManager.logMP(string.format("[SPS MP] resolveExternalSource(END terminus id=%s) -> anchor vehicle %s",
                                        tostring(partner.id), tostring(vEntry.vehicle and vEntry.vehicle.configFileName)))
                                end
                                return self:resolveVehicleSource(vEntry.vehicle)
                            end
                        end
                    end
                end
                if partner.sourceEntry ~= nil then return self:_restrictSourceToCoupling(partner.sourceEntry, partner) end
            end
            if coupling.connectedTarget ~= nil then
                local target = coupling.connectedTarget
                -- [SPS] Restrict the shared store source by the specific store coupler
                -- this tanker coupling is bonded to, so a coupler declaring #fillType
                -- only draws its own type (e.g. BGA500 LIQUIDMANURE vs DIGESTATE ports
                -- on one shared storage). Every other branch in this resolver already
                -- wraps with _restrictSourceToCoupling; this direct (non-chain) branch
                -- was the one spot returning the raw source, so the coupler tag was
                -- ignored and any type loaded. connectedPartnerCoupling is set on a
                -- direct connect (see connectCouplings). Partner nil / untagged =>
                -- unrestricted, unchanged legacy behaviour.
                local partner = coupling.connectedPartnerCoupling
                for _, pEntry in ipairs(self.registeredPlaceables) do
                    if pEntry.placeable == target then
                        return self:_restrictSourceToCoupling(pEntry.sourceEntry, partner)
                    end
                end
                for _, vEntry in ipairs(self.registeredVehicles) do
                    if vEntry.vehicle == target then return self:resolveVehicleSource(vEntry.vehicle) end
                end
            end
        end
    end
    
    -- [SPS 1.0.1.8] Physical pipe plugged into this vehicle's slurry coupling with the chain's far end
    -- lying free in the water -> infinite WATER source (the physical twin of the strap-pipe check below).
    for _, coupling in ipairs(entry.couplingEntries) do
        if coupling.valveOpen and not coupling.isConnected and coupling.physPipe ~= nil
           and self.physFreeEndWaterPlane ~= nil then
            local waterPlane, drawOk, cageMissing = self:physFreeEndWaterPlane(coupling)
            if waterPlane ~= nil then
                -- [SPS 2026-11-11] drawOk = a water cage sits on the end, under the surface (transferFill refuses a draw
                -- without it; discharge and the gravity return ignore the flag). Strap-pipe sources below carry no flag.
                return { type = 3, storage = waterPlane, waterPlane = waterPlane, drawOk = drawOk, cageMissing = cageMissing }
            end
        end
    end

    -- [SPS 1.0.2.0] Physical pipe plugged into this vehicle's slurry coupling with the chain's far end lying in a
    -- store's fill plane (William 2026-11-05: a pipe sucking from a slurry plane like the water case). Draw needs the
    -- end UNDER the surface; a deposit only needs it over the plane. Raw store source, as the open-pit arm returns it.
    -- [SPS 1.0.2.0] fix 2026-11-05: `outflow` (transferDischarge) = the litres are LEAVING the tank, so an end over the
    -- plane takes them whatever the lever says (gravity drain with the lever on FILL). The deposit uses the hole valve
    -- rule (couplingHoleValveOpen), so a rear-panel coupler (TSA) pours as soon as its panel valve is open; the
    -- submerged case keeps its own-valve test unchanged.
    for _, coupling in ipairs(entry.couplingEntries) do
        -- [SPS 1.0.2.0] 2026-11-05: no pipe needed - physFreeEndSlurrySource also answers for a tanker's bare coupler mouth
        if not coupling.isConnected and self.physFreeEndSlurrySource ~= nil
           and (coupling.valveOpen or self:couplingHoleValveOpen(entry, coupling)) then
            local se, _, submerged = self:physFreeEndSlurrySource(coupling)
            if se ~= nil then
                if submerged and coupling.valveOpen then return se end
                local depositing = outflow == true
                    or (entry.state ~= nil and entry.state.direction == SPS_DIRECTION_DISCHARGE)
                if depositing and self:couplingHoleValveOpen(entry, coupling) then return se end
            end
        end
    end

    -- (the ground-spill check for an open coupler with no pipe moved ABOVE the coupling path, 2026-11-04)

    -- Check strap pipe free end for water (before declaring no source found) - lookup in strapPipeFreeEndWaterPlane
    for _, coupling in ipairs(entry.couplingEntries) do
        if coupling.pipeId ~= nil and coupling.valveOpen then
            local waterPlane = self:strapPipeFreeEndWaterPlane(vehicle, coupling)
            if waterPlane ~= nil then
                return {
                    type = 3,
                    storage = waterPlane,
                    waterPlane = waterPlane
                }
            end
        end
    end
    
    -- No source found - this is normal when pump runs without valid connection
    return nil
end

-- ---------------------------------------------------------------------------
-- [SPS 1.0.1.8] Farm access to placeable stores — the game's own rules.
--
-- A pipe used to write straight into a placeable's Storage (setFillLevel), so a
-- tanker could fill or drain ANY store on the map regardless of who owned it, and a
-- delivery into a BGA the farm did not own vanished unpaid. Vanilla (verified in
-- ProductionPoint.lua 218-241, SellingStation.lua 319-381, LoadingStation.lua
-- 247-262, UnloadingStation.lua 295-308, AccessHandler.lua canFarmAccess):
--   * a production point (BGA) takes deliveries through a SellingStation:
--       getStoreGoods(farm) true  -> own / accessible farm: goods STORED, no money;
--       getStoreGoods(farm) false -> unowned map BGA or another farm's: a SALE,
--                                    goods are not stored, the farm is paid.
--   * a production point's loading station is owner-only;
--   * silos / barns are accessible to the owner, to EVERYONE-owned (map) objects,
--     and to farms granted access (accessHandler:canFarmAccess).
-- These helpers apply exactly that. "store" keeps the existing SPS bookkeeping
-- (DM pools, plane drive) untouched; "sell" pays through the station's own
-- sellFillType (price drop, statistics, finances) and never touches the Storage;
-- "denied" moves nothing. Entries without a placeable (legacy / synthetic) are
-- unchanged.
-- ---------------------------------------------------------------------------
SlurryPipeManager.SALE_FREE_CAPACITY = 1e9   -- a sell point never fills up

local function spsStoreFarmId(farmVehicle)
    if farmVehicle ~= nil and farmVehicle.getOwnerFarmId ~= nil then
        return farmVehicle:getOwnerFarmId()
    end
    return nil
end

-- The SellingStation a production point delivers through, or nil for any other store.
function SlurryPipeManager:getStoreSellingStation(entry)
    local placeable = entry ~= nil and entry.placeable or nil
    if placeable == nil or placeable.spec_productionPoint == nil then return nil end
    local pp = placeable.spec_productionPoint.productionPoint
    if pp == nil then return nil end
    local station = pp.unloadingStation
    if station == nil or station.sellFillType == nil or station.getStoreGoods == nil then return nil end
    return station
end

-- How a deposit into this store from this vehicle's farm is handled:
-- "store" | "sell" | "denied".
function SlurryPipeManager:getStoreDepositMode(entry, fillType, farmVehicle)
    if entry == nil or entry.type ~= SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then return "store" end
    local placeable = entry.placeable
    if placeable == nil or placeable.getOwnerFarmId == nil then return "store" end
    local farmId  = spsStoreFarmId(farmVehicle)
    local station = self:getStoreSellingStation(entry)
    if station ~= nil then
        if station:getStoreGoods(farmId, fillType) then return "store" end
        -- Not ours: vanilla sells. Only a type the station prices (never the WATER
        -- a store would otherwise convert on deposit), and only for a real farm.
        if farmId ~= nil and farmId ~= FarmManager.SPECTATOR_FARM_ID and fillType ~= nil
        and station:getIsFillTypeAllowed(fillType)
        and station.fillTypePrices ~= nil and station.fillTypePrices[fillType] ~= nil then
            return "sell"
        end
        return "denied"
    end
    if g_currentMission.accessHandler:canFarmAccess(farmId, placeable) then return "store" end
    return "denied"
end

-- May this vehicle's farm pump OUT of the store?
function SlurryPipeManager:canFarmDrawFromStore(entry, farmVehicle)
    if entry == nil or entry.type ~= SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then return true end
    local placeable = entry.placeable
    if placeable == nil or placeable.getOwnerFarmId == nil then return true end
    local farmId = spsStoreFarmId(farmVehicle)
    -- [SPS 1.0.2.0] Production point (BGA) = the general access rule, like silos / barns. The 2026-10-20 owner-only
    -- rule was stricter than the game: LoadingStation:hasFarmAccessToStorage is owner-only ONLY for per-farm storage
    -- (hasStoragePerFarm - silos, manure heaps, husbandry), a production point's loading station falls through to
    -- accessHandler:canFarmAccess, so a farm the BGA owner has granted access to may load digestate (player report
    -- 2026-11-04: "unable to receive digestate from another player's biogas plant, manure from barns works").
    return g_currentMission.accessHandler:canFarmAccess(farmId, placeable)
end

-- Free-capacity override for a deposit: nil = normal storage maths, 0 = denied,
-- SALE_FREE_CAPACITY = a sale (the station takes any amount).
function SlurryPipeManager:getStoreAccessCapacityOverride(entry, fillType, farmVehicle)
    local mode = self:getStoreDepositMode(entry, fillType, farmVehicle)
    if mode == "denied" then return 0 end
    if mode == "sell" then return SlurryPipeManager.SALE_FREE_CAPACITY end
    return nil
end

-- Blinking HUD warning, rate-limited per vehicle, only for the vehicle being driven.
function SlurryPipeManager:warnStoreNoAccess(farmVehicle)
    if farmVehicle == nil or g_currentMission.showBlinkingWarning == nil then return end
    if farmVehicle.getIsActiveForInput ~= nil and not farmVehicle:getIsActiveForInput(true) then return end
    local now = g_time or 0
    if farmVehicle._spsStoreAccessWarnAt ~= nil and now - farmVehicle._spsStoreAccessWarnAt < 2000 then return end
    farmVehicle._spsStoreAccessWarnAt = now
    g_currentMission:showBlinkingWarning(g_i18n:getText("warning_spsStoreNoAccess"), 2000)
end

function SlurryPipeManager:removeFromSource(sourceEntry, amount, fillType, farmVehicle)
    if sourceEntry == nil then return end
    if sourceEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or sourceEntry.type == "FILL_UNIT_ONLY" then
        local srcVehicle = sourceEntry.vehicle
        if srcVehicle ~= nil and srcVehicle.addFillUnitFillLevel ~= nil then
            local fui    = sourceEntry.fillUnitIndex
            local applied = srcVehicle:addFillUnitFillLevel(srcVehicle:getOwnerFarmId(), fui, -amount, fillType, ToolType.TRIGGER, nil)
            if (applied or 0) < 0 then if SPSFillSound ~= nil then SPSFillSound.mark(srcVehicle, false, self:_isPumpOn(srcVehicle)) end end   -- [SPS 2026-11-06] fill / pipe sounds; discharge (pump) sound only while the source's own pump runs

            -- BYPASS PATH (mirrors addToSource): vanilla returned 0 but the unit
            -- actually has the requested fillType at a level we can draw from. The
            -- shadowed getFillUnitSupportsToolType blocks both add and remove. Fall
            -- back to direct mutation when the vanilla path silently fails.
            if amount > 0 and (applied == nil or applied == 0)
            and srcVehicle.spec_fillUnit ~= nil
            and srcVehicle.spec_fillUnit.fillUnits ~= nil then
                local spec = srcVehicle.spec_fillUnit
                local fu   = spec.fillUnits[fui]
                if fu ~= nil and (fu.fillLevel or 0) > 0 and fu.fillType == fillType then
                    local oldFillLevel = fu.fillLevel
                    fu.fillLevel = math.max(0, oldFillLevel - amount)
                    local delta = fu.fillLevel - oldFillLevel  -- negative
                    if fu.fillLevel <= 0 then
                        -- Unit emptied: clear fillType per vanilla convention (line 1218-1228)
                        if SpecializationUtil ~= nil and SpecializationUtil.raiseEvent ~= nil then
                            SpecializationUtil.raiseEvent(srcVehicle, "onChangedFillType", fui, FillType.UNKNOWN, fu.fillType)
                        end
                        fu.fillType = FillType.UNKNOWN
                        -- Same root-vehicle state change as the fill side, so cab specs refresh
                        if srcVehicle.rootVehicle ~= nil and srcVehicle.rootVehicle.raiseStateChange ~= nil
                        and VehicleStateChange ~= nil and VehicleStateChange.FILLTYPE_CHANGE ~= nil then
                            srcVehicle.rootVehicle:raiseStateChange(VehicleStateChange.FILLTYPE_CHANGE)
                        end
                    end
                    spec.isInfoDirty = true
                    if srcVehicle.isServer and spec.dirtyFlag ~= nil and srcVehicle.raiseDirtyFlags ~= nil then
                        srcVehicle:raiseDirtyFlags(spec.dirtyFlag)
                    end
                    if SpecializationUtil ~= nil and SpecializationUtil.raiseEvent ~= nil then
                        SpecializationUtil.raiseEvent(srcVehicle, "onFillUnitFillLevelChanged",
                            fui, -amount, fillType, ToolType.TRIGGER, nil, delta)
                    end
                    if not srcVehicle._spsBypassRemoveLogged then
                        srcVehicle._spsBypassRemoveLogged = true
                    end
                end
            end
        end
    elseif sourceEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        -- [SPS 1.0.1.8] Game rule: no drawing from a store the farm has no access to.
        if not self:canFarmDrawFromStore(sourceEntry, farmVehicle) then
            self:warnStoreNoAccess(farmVehicle)
            if farmVehicle ~= nil and not farmVehicle._spsStoreDrawDeniedLogged then
                farmVehicle._spsStoreDrawDeniedLogged = true
                SlurryPipeManager.log("removeFromSource: %s denied draw from %s (farm %s has no access)",
                    tostring(farmVehicle.configFileName), tostring(sourceEntry.debugLabel), tostring(spsStoreFarmId(farmVehicle)))
            end
            return
        end
        local storage = sourceEntry.storage
        if storage ~= nil then
            local oldLevel = storage:getFillLevel(fillType) or 0
            local removed  = math.min(amount, oldLevel)
            -- Preferential-liquid draw: when pumping slurry out, more of what leaves is
            -- liquid than its plain share, so the dry matter left behind concentrates.
            -- As liquid runs low the draw is forced to be solids and DM races up, until
            -- the store jams (>=90% gauge) and the only fix is adding water.
            if sourceEntry.thickeningEnabled and removed > 0 and fillType ~= FillType.WATER then
                self:_ensureStorePools(sourceEntry)
                local total  = self:_getStoreTotalFill(sourceEntry)   -- slurry+digestate pile
                local solids = sourceEntry.solids or 0
                local liquid = math.max(0, total - solids)
                local dm     = total > 0 and (solids / total) or 0
                -- [SPS 1.0.0.10.4] Preferential-liquid draw re-derived onto the SOLIDS share.
                --
                -- Previous form:
                --   liquidOut = min(removed * (1 - dm) * DM_REMOVAL_LIQUID_BIAS, liquid, removed)
                --   solidsOut = min(removed - liquidOut, solids)
                --
                -- dm here is a TRUE dry-matter fraction, not the 0..1 gauge: DM_FRESH 0.06
                -- to DM_JAMMED 0.15. So (1 - dm) * 1.6 was never below 1.36, the first term
                -- always exceeded `removed`, liquidOut always clamped to `removed`, and
                -- solidsOut was therefore ZERO on every single draw. The solids pool became
                -- a one-way ratchet: pumping out removed volume but no dry matter, so the
                -- instant the total fell back to its pre-dilution level the DM fraction
                -- returned to exactly where it started. Net effect for the player: adding
                -- water only ever bought back the litres of water added, no matter how much
                -- was added or how long the store was agitated.
                --
                -- The bias now scales the solids share DOWN instead of scaling the liquid
                -- share UP: solids leave at dm/bias per litre, i.e. still less than their
                -- plain proportional share (so the store concentrates as it empties, which
                -- is the intended behaviour), but never zero, so dilution genuinely wins
                -- back slurry. bias = 1 remains exactly neutral.
                -- [SPS 1.0.1.4] Bias scaled by SETTLE. The liquid-first draw models a
                -- pump pulling runny liquid from beneath SETTLED sludge — but a fresh
                -- or freshly-agitated store (settle 0) is a homogeneous mixture with
                -- nothing settled to pull from under, and the unconditional 1.6 bias
                -- made even a brand-new 500,000 L store ratchet itself to a 90% jam
                -- with ~51,000 L still in it, unreachable by any finite water dosing.
                --
                -- Effective bias = 1 + (DM_REMOVAL_LIQUID_BIAS - 1) * settle:
                --   settle 0.0 (fresh / fully mixed)  -> bias 1.0: solids leave at their
                --       plain share, DM is CONSTANT while pumping, store drains to zero.
                --   settle 1.0 (fully crusted)        -> full 1.6 bias: concentrates as
                --       it empties, jams, needs water and/or mixing — unchanged.
                --   in between                        -> proportional.
                -- Agitating before pumping therefore has a real second job: it turns a
                -- concentrating draw into an honest one. Water remains the only remedy
                -- once DM itself is past the jam line.
                local settle    = math.max(0.0, math.min(1.0, sourceEntry.settle or 0))
                local biasMax   = math.max(1.0, SlurryPipeManager.DM_REMOVAL_LIQUID_BIAS or 1.0)
                local bias      = 1.0 + (biasMax - 1.0) * settle
                local solidsOut = math.min(removed * (dm / bias), solids)
                local liquidOut = math.min(removed - solidsOut, liquid)
                -- Liquid exhausted: the balance of this draw has to come out as solids.
                solidsOut       = math.min(removed - liquidOut, solids)
                sourceEntry.solids = math.max(0, solids - solidsOut)
                -- Solids can never exceed what is left in the pile. On the last litres this
                -- forces the residue solid, which is what jams a store at the very bottom.
                sourceEntry.solids = math.min(sourceEntry.solids, math.max(0, total - removed))
            end
            storage:setFillLevel(math.max(0, oldLevel - removed), fillType)
            if sourceEntry.thickeningEnabled then
                sourceEntry._lastTotal = self:_getStoreTotalFill(sourceEntry)
            end
        end
    elseif sourceEntry.type == 3 then  -- Water source (infinite)
        -- Water planes have infinite capacity, no removal needed
        -- Visual/sound effects could be added here
    elseif sourceEntry.type == SPS_SOURCE_TYPE_BUYING_STATION then
        -- [SPS 1.0.0.9.26] Infinite paid source — nothing to decrement; the
        -- per-litre charge already happened inside the vanilla
        -- addFillLevelToFillableObject call (transferFillFromBuyingStation).
    end
end

function SlurryPipeManager:addToSource(sourceEntry, amount, fillType, farmVehicle)
    if sourceEntry == nil then return end
    
    if sourceEntry.type == SlurryNodeUtil.SOURCE_TYPE_FILL_VOLUME or sourceEntry.type == "FILL_UNIT_ONLY" then
        local destVehicle = sourceEntry.vehicle
        if destVehicle ~= nil and destVehicle.addFillUnitFillLevel ~= nil then
            local farmId = destVehicle:getOwnerFarmId()
            local fui    = sourceEntry.fillUnitIndex

            -- Lazy inject ToolType.TRIGGER into the fillUnit's supportedToolTypes,
            -- with verbose first-call-per-vehicle diagnostics to see exactly which gate
            -- (if any) silently fails. Flag prevents log spam after first attempt.
            if not destVehicle._spsTriggerInjectAttempted then
                destVehicle._spsTriggerInjectAttempted = true
                local hasTT      = ToolType ~= nil
                local hasTTTrig  = hasTT and ToolType.TRIGGER ~= nil
                local hasSpec    = destVehicle.spec_fillUnit ~= nil
                local hasFUList  = hasSpec and destVehicle.spec_fillUnit.fillUnits ~= nil
                local fu         = hasFUList and destVehicle.spec_fillUnit.fillUnits[fui] or nil
                local hasSTT     = fu ~= nil and fu.supportedToolTypes ~= nil
                local sttBefore  = hasSTT and fu.supportedToolTypes[hasTTTrig and ToolType.TRIGGER or 0] or nil
                if hasTTTrig and hasSTT then
                    fu.supportedToolTypes[ToolType.TRIGGER] = true
                    local sttAfter      = fu.supportedToolTypes[ToolType.TRIGGER]
                    local getterTool    = destVehicle:getFillUnitSupportsToolType(fui, ToolType.TRIGGER)
                    local getterFill    = destVehicle:getFillUnitSupportsFillType(fui, fillType)
                    local getterCombo   = destVehicle:getFillUnitSupportsToolTypeAndFillType(fui, ToolType.TRIGGER, fillType)
                    -- Dump function refs to detect overwrites
                    -- Dump every toolType key present in the table
                    local keys = {}
                    for k, v in pairs(fu.supportedToolTypes) do
                        keys[#keys + 1] = tostring(k) .. "=" .. tostring(v)
                    end
                    -- Dump all ToolType constants we can see
                    if ToolType ~= nil then
                        local tt = {}
                        for k, v in pairs(ToolType) do
                            if type(v) == "number" then
                                tt[#tt + 1] = tostring(k) .. "=" .. tostring(v)
                            end
                        end
                    end
                else
                end
            end

            local applied = destVehicle:addFillUnitFillLevel(farmId, fui, amount, fillType, ToolType.TRIGGER, nil)
            if (applied or 0) > 0 then if SPSFillSound ~= nil then SPSFillSound.mark(destVehicle, true) end end   -- [SPS 2026-11-06] fill / pipe sounds

            -- [SPS 1.0.0.9.17] EMPTY-FILL STALL DIAGNOSTIC (dedi field report:
            -- empty tanks refuse to fill until 1 l is seeded by EDC, then flow
            -- normally). Fires ONCE per vehicle per session and ONLY when the
            -- stall condition actually holds, so healthy play prints nothing.
            -- Captures every gate the vanilla call and the bypass depend on —
            -- the next report log names the failing gate byte-for-byte.
            if amount > 0 and (applied == nil or applied == 0)
            and (destVehicle:getFillUnitFillLevel(fui) or 0) <= 0.001
            and not destVehicle._spsEmptyFillStallLogged then
                destVehicle._spsEmptyFillStallLogged = true
                local fuT = destVehicle.spec_fillUnit ~= nil and destVehicle.spec_fillUnit.fillUnits ~= nil
                    and destVehicle.spec_fillUnit.fillUnits[fui] or nil
                print(string.format(
                    "[SPS FILLSTALL] %s fui=%d fillType=%s amount=%.2f | allows=%s supportsFT=%s supportsTT+FT=%s | unit.fillType=%s level=%.2f cap=%s farmId=%s isServer=%s",
                    tostring(destVehicle.configFileName), fui,
                    tostring(g_fillTypeManager:getFillTypeNameByIndex(fillType) or fillType), amount,
                    tostring(destVehicle.getFillUnitAllowsFillType ~= nil and destVehicle:getFillUnitAllowsFillType(fui, fillType)),
                    tostring(destVehicle.getFillUnitSupportsFillType ~= nil and destVehicle:getFillUnitSupportsFillType(fui, fillType)),
                    tostring(destVehicle.getFillUnitSupportsToolTypeAndFillType ~= nil and destVehicle:getFillUnitSupportsToolTypeAndFillType(fui, ToolType.TRIGGER, fillType)),
                    tostring(fuT ~= nil and g_fillTypeManager:getFillTypeNameByIndex(fuT.fillType) or "?"),
                    destVehicle:getFillUnitFillLevel(fui) or -1,
                    tostring(fuT ~= nil and fuT.capacity or "?"),
                    tostring(farmId), tostring(destVehicle.isServer)))
            end

            -- BYPASS PATH: vanilla returned 0 but the fillUnit is legitimately fillable
            -- (allowsFillType=true, freeCapacity>0). A spec override in the vehicle's
            -- type chain is shadowing getFillUnitSupportsToolType and returning false
            -- despite supportedToolTypes containing all tool types. Replicate what
            -- vanilla addFillUnitFillLevel does AFTER its gate. Only fires when the
            -- vanilla call genuinely failed, so unaffected for slurry tankers / cobra.
            -- [SPS 1.0.0.9.18] ROOT CAUSE (FillUnit.lua, verified):
            --   * getFillUnitAllowsFillType (835-846) = supportedFillTypes[ft]
            --     AND (same type OR level/capacity <= fillTypeChangeThreshold)
            --     -> an EMPTY unit auto-passes for every SUPPORTED type. Vanilla
            --     itself never blocks empty units.
            --   * addFillUnitFillLevel's same-type fast path (1176-1177) skips
            --     the allows check entirely — which is why seeding 1 l with EDC
            --     "fixed" it in the field: with the type set, the poisoned
            --     getter is never consulted again.
            --   => the dedi empty-fill stall is a vehicle spec OVERRIDING the
            --     allows/supports getters to refuse while empty. This bypass
            --     was gated on that same overridable getter, so it never fired
            --     for exactly the vehicles that needed it. Gate now mirrors
            --     vanilla's RAW acceptance: the supportedFillTypes table read
            --     (FillUnit.lua line 802) — un-poisonable.
            local rawSupportsFT = false
            if destVehicle.spec_fillUnit ~= nil and destVehicle.spec_fillUnit.fillUnits ~= nil then
                local fuChk = destVehicle.spec_fillUnit.fillUnits[fui]
                rawSupportsFT = fuChk ~= nil and fuChk.supportedFillTypes ~= nil
                    and fuChk.supportedFillTypes[fillType] == true
            end
            if amount > 0 and (applied == nil or applied == 0)
            and rawSupportsFT
            and destVehicle.spec_fillUnit ~= nil
            and destVehicle.spec_fillUnit.fillUnits ~= nil then
                local spec = destVehicle.spec_fillUnit
                local fu   = spec.fillUnits[fui]
                if fu ~= nil then
                    -- Vanilla mass-limit parity (FillUnit.lua 1174-1186): hard
                    -- stop at max component mass, then clamp the delta by the
                    -- remaining mass budget.
                    if not fu.ignoreFillLimit and g_currentMission ~= nil
                    and g_currentMission.missionInfo ~= nil
                    and g_currentMission.missionInfo.trailerFillLimit then
                        if destVehicle.getMaxComponentMassReached ~= nil
                        and destVehicle:getMaxComponentMassReached() then
                            return
                        end
                        if destVehicle.isServer and destVehicle.getAvailableComponentMass ~= nil then
                            local maxMassToApply = destVehicle:getAvailableComponentMass()
                            local fillTypeDesc = g_fillTypeManager:getFillTypeByIndex(fillType)
                            if fillTypeDesc ~= nil and fillTypeDesc.massPerLiter ~= 0 then
                                amount = math.min(amount, maxMassToApply / fillTypeDesc.massPerLiter)
                            end
                        end
                    end
                    local oldFillLevel = fu.fillLevel or 0
                    local capacity     = (fu.capacity ~= nil and fu.capacity > 0) and fu.capacity or math.huge
                    local fillTypeChanged = false
                    -- Change fillType if differs and unit is empty (mirrors vanilla line 1193-1213)
                    if fu.fillType ~= fillType and oldFillLevel <= 0 then
                        fu.fillType = fillType
                        fillTypeChanged = true
                    end
                    fu.fillLevel = math.max(0, math.min(capacity, oldFillLevel + amount))
                    if fu.fillLevel > 0 then
                        fu.lastValidFillType = fu.fillType
                    end
                    applied = fu.fillLevel - oldFillLevel
                    spec.isInfoDirty = true
                    -- Mark dirty for multiplayer sync
                    if destVehicle.isServer and spec.dirtyFlag ~= nil and destVehicle.raiseDirtyFlags ~= nil then
                        destVehicle:raiseDirtyFlags(spec.dirtyFlag)
                    end
                    -- On fillType change: raise FILLTYPE_CHANGE state on root vehicle (vanilla
                    -- line 1209) and per-spec onChangedFillType (line 1210). Without these,
                    -- downstream specs (e.g. TurnOnVehicle, Sprayer) don't refresh their cab
                    -- action events, so vanilla 'Turn on sprayer' (B) stays hidden after fill.
                    if fillTypeChanged then
                        if destVehicle.rootVehicle ~= nil and destVehicle.rootVehicle.raiseStateChange ~= nil
                        and VehicleStateChange ~= nil and VehicleStateChange.FILLTYPE_CHANGE ~= nil then
                            destVehicle.rootVehicle:raiseStateChange(VehicleStateChange.FILLTYPE_CHANGE)
                        end
                        if SpecializationUtil ~= nil and SpecializationUtil.raiseEvent ~= nil then
                            SpecializationUtil.raiseEvent(destVehicle, "onChangedFillType",
                                fui, fillType, FillType.UNKNOWN)
                        end
                    end
                    -- Raise the standard fill change event so UI/sound/dashboards update
                    if SpecializationUtil ~= nil and SpecializationUtil.raiseEvent ~= nil then
                        SpecializationUtil.raiseEvent(destVehicle, "onFillUnitFillLevelChanged",
                            fui, amount, fillType, ToolType.TRIGGER, nil, applied)
                    end
                    if not destVehicle._spsBypassLogged then
                        destVehicle._spsBypassLogged = true
                    end
                end
            end
            -- DIAGNOSTIC: fire once per second per vehicle if applied=0 despite a positive request
            if amount > 0 and (applied == nil or applied == 0) then
                local nowMs = g_time or 0
                destVehicle._spsDiagLastMs = destVehicle._spsDiagLastMs or 0
                if nowMs - destVehicle._spsDiagLastMs >= 1000 then
                    destVehicle._spsDiagLastMs = nowMs
                    local spec       = destVehicle.spec_fillUnit
                    local fu         = spec and spec.fillUnits and spec.fillUnits[fui] or nil
                    local sToolTrig  = destVehicle:getFillUnitSupportsToolType(fui, ToolType.TRIGGER)
                    local sFillType  = destVehicle:getFillUnitSupportsFillType(fui, fillType)
                    local allowFT    = destVehicle:getFillUnitAllowsFillType(fui, fillType)
                end
            end

            -- [SPS SPRAY] Deposit trace — only for sprayer-registered destinations,
            -- throttled to once/sec/vehicle. Shows whether vanilla addFillUnitFillLevel
            -- landed, whether the cover-bypass had to fire, the tool/fill-type gate
            -- getters, cover state, and the resulting level/type on the sprayer unit.
            if SlurryPipeManager.SPRAYER_TRACE
            and g_slurryPipeManager ~= nil
            and g_slurryPipeManager:isSprayerVehicleRegistered(destVehicle) then
                local nowMs = g_time or 0
                destVehicle._spsSprayDepLastMs = destVehicle._spsSprayDepLastMs or 0
                if nowMs - destVehicle._spsSprayDepLastMs >= 1000 then
                    destVehicle._spsSprayDepLastMs = nowMs
                    local spec       = destVehicle.spec_fillUnit
                    local fu         = spec and spec.fillUnits and spec.fillUnits[fui] or nil
                    local sToolTrig  = destVehicle:getFillUnitSupportsToolType(fui, ToolType.TRIGGER)
                    local sFillType  = destVehicle:getFillUnitSupportsFillType(fui, fillType)
                    local allowFT    = destVehicle:getFillUnitAllowsFillType(fui, fillType)
                    local coverState = destVehicle.spec_cover ~= nil and destVehicle.spec_cover.state or "no-cover"
                    SlurryPipeManager.sprayTrace(
                        "addToSource[%s] fui=%s req=%.2f applied=%s | supportsTrigger=%s supportsFill=%s allowsFill=%s cover=%s | level=%s type=%s",
                        tostring(destVehicle.configFileName), tostring(fui), amount, tostring(applied),
                        tostring(sToolTrig), tostring(sFillType), tostring(allowFT), tostring(coverState),
                        fu ~= nil and tostring(fu.fillLevel) or "?", fu ~= nil and tostring(fu.fillType) or "?")
                end
            end
        end
    elseif sourceEntry.type == SlurryNodeUtil.SOURCE_TYPE_STORAGE_PLANE then
        -- [SPS 1.0.1.8] Game rule: own/accessible store -> stored; a BGA the farm
        -- does not own -> SOLD through its SellingStation (paid, not stored); any
        -- other store the farm cannot access -> nothing moves.
        local mode = self:getStoreDepositMode(sourceEntry, fillType, farmVehicle)
        if mode == "denied" then
            self:warnStoreNoAccess(farmVehicle)
            if farmVehicle ~= nil and not farmVehicle._spsStoreDepositDeniedLogged then
                farmVehicle._spsStoreDepositDeniedLogged = true
                SlurryPipeManager.log("addToSource: %s denied deposit into %s (farm %s has no access / type not sellable)",
                    tostring(farmVehicle.configFileName), tostring(sourceEntry.debugLabel), tostring(spsStoreFarmId(farmVehicle)))
            end
            return
        elseif mode == "sell" then
            local station = self:getStoreSellingStation(sourceEntry)
            local farmId  = spsStoreFarmId(farmVehicle)
            if station ~= nil and farmId ~= nil and amount > 0 and g_currentMission:getIsServer() then
                local price = station:sellFillType(farmId, amount, fillType, ToolType.TRIGGER)
                if farmVehicle ~= nil and not farmVehicle._spsStoreSaleLogged then
                    farmVehicle._spsStoreSaleLogged = true
                    SlurryPipeManager.log("addToSource: %s SELLING %s to %s (not owned by farm %s) - first batch %.1f L for %s",
                        tostring(farmVehicle.configFileName), tostring(g_fillTypeManager:getFillTypeNameByIndex(fillType) or fillType),
                        tostring(sourceEntry.debugLabel), tostring(farmId), amount, tostring(price))
                end
            end
            return
        end
        local storage = sourceEntry.storage
        if storage ~= nil then
            -- Convert an unsupported incoming type (e.g. WATER) to the store's native
            -- slurry/digestate type as it enters.
            local depositFillType = self:resolveStoreDepositFillType(sourceEntry, fillType)
            local free  = storage:getFreeCapacity(depositFillType) or 0
            local toAdd = math.min(amount, free)
            if toAdd > 0 then
                -- Re-blend the store's dry matter: slurry/digestate adds solids at the
                -- tanker's carried DM; water adds volume but no dry matter, so it dilutes
                -- the store (the only lever that lowers DM).
                if sourceEntry.thickeningEnabled then
                    self:_ensureStorePools(sourceEntry)
                    local solidsIn = 0
                    local crustIn  = 0
                    if fillType ~= FillType.WATER and farmVehicle ~= nil then
                        solidsIn = toAdd * self:gaugeToDM(self:getTankerThickness(farmVehicle))
                        crustIn  = self:getTankerCrust(farmVehicle)
                    end
                    sourceEntry.solids = (sourceEntry.solids or 0) + solidsIn
                    -- [SPS 1.0.2.0] the store's crust is volume-blended with what comes in
                    -- (a tanker's carried crust; water dilutes it) - see applyStoreCrustBlend.
                    self:applyStoreCrustBlend(sourceEntry, self:_getStoreTotalFill(sourceEntry), toAdd, crustIn)
                end
                storage:setFillLevel((storage:getFillLevel(depositFillType) or 0) + toAdd, depositFillType)
                if sourceEntry.thickeningEnabled then
                    sourceEntry._lastTotal = self:_getStoreTotalFill(sourceEntry)
                end
            end
        end
    elseif sourceEntry.type == 3 then  -- Water source (infinite capacity)
        -- Water returns to water plane (infinite capacity, no action needed)
    elseif sourceEntry.type == SPS_SOURCE_TYPE_BUYING_STATION then
        -- [SPS 1.0.2.0] BUY + SELL POINT (William 2026-11-02): a buying station whose SPS config carries
        -- <buyingStation sellPriceScale="..."> (optionally sellFillTypes="A B") also BUYS the farm's slurry. The
        -- litres vanish (the station has no storage) and the farm is paid pricePerLiter x sellPriceScale x the
        -- economy multiplier, booked under the station's own money type (vanilla selling stations use the same
        -- "soldMaterials" type). Server only - tickFlow runs on the server.
        local scale = sourceEntry.sellScales ~= nil and sourceEntry.sellScales[fillType] or nil
        if scale ~= nil then
            local farmId = spsStoreFarmId(farmVehicle)
            if farmId ~= nil and amount > 0 and g_currentMission ~= nil and g_currentMission:getIsServer() then
                local ftDesc = g_fillTypeManager:getFillTypeByIndex(fillType)
                local pricePerLiter = scale * (ftDesc ~= nil and ftDesc.pricePerLiter or 0) * EconomyManager.getPriceMultiplier(fillType)
                local price = pricePerLiter * amount
                if price > 0 then
                    local moneyType = (sourceEntry.station ~= nil and sourceEntry.station.moneyChangeType) or MoneyType.SOLD_PRODUCTS
                    g_currentMission:addMoney(price, farmId, moneyType, true)
                    if farmVehicle ~= nil and not farmVehicle._spsBuyStationSaleLogged then
                        farmVehicle._spsBuyStationSaleLogged = true
                        SlurryPipeManager.log("addToSource: %s SELLING %s to %s - first batch %.1f L for %.2f (scale %.2f)",
                            tostring(farmVehicle.configFileName), tostring(g_fillTypeManager:getFillTypeNameByIndex(fillType) or fillType),
                            tostring(sourceEntry.debugLabel), amount, price, scale)
                    end
                end
            end
            return
        end
        -- [SPS 1.0.0.9.26] Otherwise a buying station is a FILL-only source, never a
        -- destination (its couplers ship flowDirection="FILL", which blocks
        -- discharge upstream in tickFlow). Unreachable by design — hard no-op
        -- so a mis-authored config can never dump slurry into thin air paid
        -- or unpaid.
        if not (self._loggedBuyStationDepositBlock == true) then
            self._loggedBuyStationDepositBlock = true
            SlurryPipeManager.log("addToSource: deposit into buying station blocked (FILL-only source)")
        end
    elseif sourceEntry.type == SPS_SOURCE_TYPE_GROUND_SPILL then
        -- [SPS 1.0.2.0] LEAK: the litres are gone; they feed the puddle under the free pipe end (server; SPSSpill
        -- broadcasts the puddle to every client).
        if sourceEntry.pourTarget ~= nil then
            -- [SPS 1.0.2.3] 2026-12-26 water into a fill point (trough), no puddle
            self:pourInto(sourceEntry.pourTarget, amount,
                farmVehicle ~= nil and farmVehicle.getOwnerFarmId ~= nil and farmVehicle:getOwnerFarmId() or nil)
        elseif SPSSpill ~= nil and SPSSpill.addLitres ~= nil then
            SPSSpill.addLitres(sourceEntry.x, sourceEntry.y, sourceEntry.z, amount, fillType)
        end
        if farmVehicle ~= nil and not farmVehicle._spsSpillLogged then
            farmVehicle._spsSpillLogged = true
            SlurryPipeManager.log("addToSource: %s LEAKING %s onto the ground at %.1f %.1f %.1f (pipe end free, valve open)",
                tostring(farmVehicle.configFileName), tostring(g_fillTypeManager:getFillTypeNameByIndex(fillType) or fillType),
                sourceEntry.x or 0, sourceEntry.y or 0, sourceEntry.z or 0)
        end
    end
end

-- [SPS MP] Remote engine-sound application. The pump/valve toggles play the
-- engine loop sample only on the initiating machine; the state events carried
-- the flag but never touched sound, so the other machine's keybind text updated
-- while staying silent. Called from the event run() bodies. Safe on a dedicated
-- server: isClient is false there, and g_soundManager is guarded.
function SlurryPipeManager:applyPumpSound(vehicle, running)
    if vehicle == nil or not vehicle.isClient or g_soundManager == nil then return end
    local entry = self:getVehicleEntry(vehicle)
    if entry ~= nil and entry.engineLoopSample ~= nil then
        if running then
            g_soundManager:playSample(entry.engineLoopSample)
        else
            g_soundManager:stopSample(entry.engineLoopSample)
        end
    end
end

-- [SPS 1.0.2.0] attachedCouplers: the fill unit of the coupler host that the implement's couplers fill / empty (the host's
-- first arm's, else its first coupling's, else 1). Shared by tickFlow and the leak streams (SPSM_Leaks).
function SlurryPipeManager:getCouplerHostFillUnit(host)
    local hostEntry = self:getVehicleEntry(host)
    if hostEntry ~= nil then
        if #hostEntry.armEntries > 0 then return hostEntry.armEntries[1].fillUnitIndex or 1 end
        if #hostEntry.couplingEntries > 0 then return hostEntry.couplingEntries[1].fillUnitIndex or 1 end
    end
    return 1
end

-- [SPS 1.0.2.0] attachedCouplers: the registered tanker this implement is hitched to (its coupler host), or nil.
-- Walks up the attacher chain past other implements to the first registered non-implement vehicle.
function SlurryPipeManager:getCouplerHost(vehicle)
    local entry = self:getVehicleEntry(vehicle)
    if entry == nil or entry.attachedCouplers ~= true then return nil end
    local v, guard = vehicle, 0
    while v ~= nil and v.getAttacherVehicle ~= nil and guard < 8 do
        local up = v:getAttacherVehicle()
        if up == nil or up == v then return nil end
        local upEntry = self:getVehicleEntry(up)
        if upEntry ~= nil and upEntry.isSpreaderImplement ~= true then return up end
        v = up; guard = guard + 1
    end
    return nil
end
