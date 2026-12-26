-- FS25_SlurryPipeSystem 
-- Author: Oscar Mods 
-- Version: 1.0.0.9.30

-- SPSPipeActivatable.lua
-- FS25_SlurryPipeSystem

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSPipeActivatable 1.0.0.9.30 loaded") end

SPSPipeActivatable = {}
SPSPipeActivatable.__index = SPSPipeActivatable

SPSPipeActivatable.ACTIVATE_RADIUS = 1.8    -- metres, player must be within this distance
SPSPipeActivatable.HOLD_THRESHOLD  = 0.8    -- seconds for long-press valve toggle

function SPSPipeActivatable.new(vehicle, coupling)
    local self         = setmetatable({}, SPSPipeActivatable)
    self.vehicle       = vehicle    -- owning vehicle (nil for placeables)
    self.coupling      = coupling
    self.activateText  = ""
    self._holdTime     = 0
    self._isHolding    = false
    self._longFired    = false
    self._actionEventId = nil
    return self
end

function SPSPipeActivatable:delete()
    if g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        g_currentMission.activatableObjectsSystem:removeActivatable(self)
    end
end

-- ---------------------------------------------------------------------------
-- ActivatableObjectsSystem interface
-- ---------------------------------------------------------------------------
function SPSPipeActivatable:getIsActivatable(dirX, dirY, dirZ)
    if SPSAccess ~= nil and not SPSAccess.localCanUse(self.vehicle) then return false end   -- [SPS 1.0.1.8] farm permission
    if g_localPlayer == nil then return false end
    -- [SPS 1.0.1.8] pipe mode: physical pipes only -> no original connect prompt; the valve /
    -- disconnect prompt stays for a coupling that a PHYSICAL pipe has connected (valves, pump, flow).
    -- [SPS 1.0.1.8] ...or whose physical pipe chain ends free in the water (water intake, see
    -- SPSM_PhysPipes physFreeEndWaterPlane): the valve must be reachable there too.
    -- [SPS 1.0.2.0] ...or lying free on the ground with "Pipe leakage" on (physCouplingIsSpilling): valve reachable.
    -- [SPS 1.0.2.0] ...and a coupler with its OWN manual valve is always reachable in pipe mode: the valve can be opened and
    -- closed at any time, pipe or no pipe (William 2026-11-02).
    if g_slurryPipeManager ~= nil and g_slurryPipeManager.physicalPipesEnabled == true then
        local ownManualValve = self.coupling.valveType == SPS_VALVE_TYPE_MANUAL and not self.coupling.valveFromRearControl
            and not self.coupling.isChainTerminus and not self.coupling.isChainStart
        local pipeConnectedLike = self.coupling.physPipe ~= nil
            and (self.coupling.isConnected or g_slurryPipeManager:physCouplingIsLiquidFed(self.coupling)   -- [SPS 1.0.2.0] water or slurry
                 or (g_slurryPipeManager.physCouplingIsSpilling ~= nil and g_slurryPipeManager:physCouplingIsSpilling(self.coupling)))
        local handClamp = g_slurryPipeManager.physClampManual ~= nil and g_slurryPipeManager:physClampManual(self.coupling)
        if not ownManualValve and not pipeConnectedLike and not handClamp then return false end
    end
    if self.coupling.mountNode == nil or not entityExists(self.coupling.mountNode) then return false end
    -- AI guard: hide activatable when the owning vehicle's root is AI-driven.
    if self.vehicle ~= nil
    and SlurryPipeSystemOverride ~= nil
    and SlurryPipeSystemOverride.isAIControlled(self.vehicle) then
        return false
    end
    local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
    -- The player must stand inside this coupling's own arc triangle for it to be
    -- selected — that is what the arc is for. Only fall back to a proximity radius
    -- when the coupling has no resolvable arc geometry.
    local useArc = false
    if g_slurryPipeManager ~= nil then
        local apex, arc1, arc2 = g_slurryPipeManager:_getCouplingArcNodes(self.coupling)
        if apex ~= nil and arc1 ~= nil and arc2 ~= nil and entityExists(apex) then
            useArc = true
        end
    end
    if useArc then
        if not g_slurryPipeManager:isPointInCouplingArc(self.coupling, px, pz) then return false end
    else
        local cx, cy, cz = getWorldTranslation(self.coupling.mountNode)
        local dist = MathUtil.vector3Length(px - cx, py - cy, pz - cz)
        if dist > SPSPipeActivatable.ACTIVATE_RADIUS then return false end
    end
    local state = self:_getState()
    return state ~= nil
end

function SPSPipeActivatable:getDistance(posX, posY, posZ)
    if self.coupling.mountNode == nil or not entityExists(self.coupling.mountNode) then return math.huge end
    local cx, cy, cz = getWorldTranslation(self.coupling.mountNode)
    return MathUtil.vector3Length(posX - cx, posY - cy, posZ - cz)
end

function SPSPipeActivatable:activate()
    self._holdTime  = 0
    self._isHolding = false
    self._longFired = false
    self.activateText = self:_buildActivateText()
end

function SPSPipeActivatable:deactivate()
    self._isHolding = false
    self._holdTime  = 0
    self._longFired = false
end

function SPSPipeActivatable:update(dt)
    -- Update display text each frame
    self.activateText = self:_buildActivateText()
    if self._actionEventId ~= nil then
        g_inputBinding:setActionEventText(self._actionEventId, self.activateText)
    end

    -- Hold timer for valve toggle
    if self._isHolding and not self._longFired then
        self._holdTime = self._holdTime + dt * 0.001
        if self._holdTime >= SPSPipeActivatable.HOLD_THRESHOLD then
            self._longFired = true
            self:_onLongPress()
        end
    end
end

-- Called by ActivatableObjectsSystem when player presses ACTIVATE_OBJECT
-- We use registerCustomInput to intercept so we can track press/release.
function SPSPipeActivatable:run()
    -- This is only called when registerCustomInput is NOT used.
    -- Since we always use registerCustomInput, this is a fallback.
    self:_onShortPress()
end

function SPSPipeActivatable:registerCustomInput(inputContext)
    self._holdTime  = 0
    self._isHolding = false
    self._longFired = false

    -- ActivatableObjectsSystem:registerInput already calls beginActionEventsModification
    -- before invoking this function and endActionEventsModification after it returns.
    -- Do NOT call begin/end here — doing so causes a double-wrap and crashes.
    local _, id = g_inputBinding:registerActionEvent(
        InputAction.ACTIVATE_OBJECT,
        self,
        self._onActivateInput,
        true,   -- triggerDown
        true,   -- triggerUp
        false,  -- triggerAlways
        true,   -- activeAlways
        nil,
        true,
        false
    )
    if id ~= nil then
        self._actionEventId = id
        g_inputBinding:setActionEventText(id, self:_buildActivateText())
        g_inputBinding:setActionEventTextPriority(id, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(id, true)
    end
end

function SPSPipeActivatable:removeCustomInput()
    if self._actionEventId ~= nil then
        g_inputBinding:removeActionEvent(self._actionEventId)
        self._actionEventId = nil
    end
    self._isHolding = false
    self._holdTime  = 0
    self._longFired = false
end

-- ---------------------------------------------------------------------------
-- Internal
-- ---------------------------------------------------------------------------
function SPSPipeActivatable:_onActivateInput(actionName, inputValue, callbackState, isAnalog)
    if inputValue > 0 then
        -- Press down
        self._isHolding = true
        self._holdTime  = 0
        self._longFired = false
    else
        -- Release
        if self._isHolding and not self._longFired then
            self:_onShortPress()
        end
        self._isHolding = false
        self._holdTime  = 0
        self._longFired = false
    end
end

function SPSPipeActivatable:_onShortPress()
    local state = self:_getState()
    if state == "connect" then
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onCouplerConnect(self.vehicle, self.coupling)
        end
    elseif state == "disconnectOrOpenValve" or state == "disconnectOnly" then
        -- Short press = disconnect
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onCouplerDisconnect(self.vehicle, self.coupling)
        end
    elseif state == "closeClamp" or state == "openClamp" then
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:couplerClampRequest(self.vehicle or self.coupling.placeable, self.coupling, state == "closeClamp")
        end
    end
    -- In "closeValve" state, short press does nothing — only long press works
end

function SPSPipeActivatable:_onLongPress()
    local state = self:_getState()
    if state == "disconnectOrOpenValve" or state == "openValve" then
        -- Long press = open valve ("openValve" = pipe mode, nothing connected)
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onValveOpen(self.vehicle, self.coupling)
        end
    elseif state == "closeValve" then
        -- Long press = close valve
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onValveClose(self.vehicle, self.coupling)
        end
    end
end

-- Returns the current logical state for this coupling, or nil if not activatable.
function SPSPipeActivatable:_getState()
    local coupling = self.coupling
    -- Deployable coupling not yet deployed — not activatable
    if coupling.deployable and not coupling.isDeployed then return nil end
    -- [SPS 1.0.1.8] A physical pipe whose far end lies in the water counts as connected (water intake).
    local connectedLike = coupling.isConnected
        or (coupling.physPipe ~= nil and g_slurryPipeManager ~= nil
            and ((g_slurryPipeManager.physCouplingIsLiquidFed ~= nil and g_slurryPipeManager:physCouplingIsLiquidFed(coupling))   -- [SPS 1.0.2.0] water or slurry
                 or (g_slurryPipeManager.physCouplingIsSpilling ~= nil and g_slurryPipeManager:physCouplingIsSpilling(coupling))))   -- [SPS 1.0.2.0] leak
    if not connectedLike then
        -- [SPS 1.0.2.0] PIPE MODE: the coupler's own MANUAL valve opens and closes at any time - no pipe, a loose pipe,
        -- a pipe end in the air (William 2026-11-02). With "Pipe leakage" on, an open valve pours onto the ground under
        -- the coupler (no pipe) or under the free pipe end. The original "connect" prompt never shows in pipe mode.
        if g_slurryPipeManager ~= nil and g_slurryPipeManager.physicalPipesEnabled == true then
            if coupling.valveType == SPS_VALVE_TYPE_MANUAL and not coupling.valveFromRearControl
               and not coupling.isChainTerminus and not coupling.isChainStart then
                if self:_icOwnsValve() then return self:_clampState() end   -- [SPS 1.0.2.2 IC] the click point has the valve
                return coupling.valveOpen and "closeValve" or "openValve"
            end
            return self:_clampState()
        end
        if g_slurryPipeManager ~= nil then
            -- If this coupling is a chain anchor with segments, block connect to random couplers.
            -- Exception: if the chain's bez pipe (chainStartCoupling) is disconnected,
            -- allow findOverlappingCoupler to run so the vehicle can reconnect to its chain start.
            for _, chain in ipairs(g_slurryPipeManager.pipeChains) do
                if chain.anchorCoupling == coupling and #chain.segments > 0 then
                    local seg1 = chain.segments[1]
                    local bezDisconnected = seg1 ~= nil
                        and seg1.chainStartCoupling ~= nil
                        and not seg1.chainStartCoupling.isConnected
                    if not bezDisconnected then
                        return nil
                    end
                    break
                end
            end
            local other = g_slurryPipeManager:findOverlappingCoupler(coupling)
            if other ~= nil then return "connect" end
        end
        return nil
    else
        -- Connected
        if coupling.isChainTerminus or coupling.isChainStart then
            -- Chain terminus and chain start connections are internal junctions — no activatable when connected
            return nil
        end
        if coupling.valveFromRearControl then
            -- Valve is controlled from the rear node only — connect/disconnect here
            return "disconnectOnly"
        end
        if coupling.valveType == SPS_VALVE_TYPE_HYDRAULIC then
            -- Valve is cab-controlled — only allow disconnect, no valve prompts
            return "disconnectOnly"
        end
        -- [SPS 1.0.0.9.30] Valve-less coupler (valveType="NONE", e.g. the baseTank
        -- and separator store couplers): there is no valve to open, so never offer
        -- the "Disconnect / Open Valve" prompt — disconnect only. Flow is
        -- unaffected: the separator ignores valve state entirely, and
        -- tanker-driven flow is gated by the VEHICLE coupling's valve, which
        -- applyValveState mirrors onto this partner for the effect gate.
        if coupling.valveType == SPS_VALVE_TYPE_NONE then
            return "disconnectOnly"
        end
        -- [SPS 1.0.2.2 IC] pipe mode + a valve click point on this coupler: the hold-R valve prompt goes (the pipe itself
        -- is taken off by hand in pipe mode, never by R)
        if self:_icOwnsValve() then return self:_clampState() end
        if coupling.valveOpen then
            return "closeValve"
        else
            return "disconnectOrOpenValve"
        end
    end
end

-- [SPS 1.0.2.2 IC] Interactive Control has this coupler's valve for THIS player (pipe mode only - with original pipes
-- the click points are blocked and the keys do everything).
function SPSPipeActivatable:_icOwnsValve()
    local mgr = g_slurryPipeManager
    local owner = self.vehicle or self.coupling.placeable   -- [SPS 1.0.2.3] a placeable's coupler too
    if mgr == nil or mgr.physicalPipesEnabled ~= true or owner == nil then return false end
    return SPSInteractiveControl ~= nil and SPSInteractiveControl.owns ~= nil
        and SPSInteractiveControl.owns(owner, "SPS_COUPLER_VALVE", self.coupling.id)
end

-- [SPS 1.0.2.2 IC] A hand clamp whose click point this player cannot use (their Interactive Control is switched off):
-- R at the coupler works the clamp instead, so the tanker is never stuck. nil = nothing to offer.
function SPSPipeActivatable:_clampState()
    local mgr = g_slurryPipeManager
    local owner = self.vehicle or self.coupling.placeable   -- [SPS 1.0.2.3] a placeable's coupler too
    if mgr == nil or owner == nil or mgr.physClampManual == nil or not mgr:physClampManual(self.coupling) then return nil end
    if SPSInteractiveControl ~= nil and SPSInteractiveControl.localUsable ~= nil and SPSInteractiveControl.localUsable() then return nil end
    return self.coupling.clampClosed and "openClamp" or "closeClamp"
end

function SPSPipeActivatable:_buildActivateText()
    local state = self:_getState()
    if state == "connect" then
        return g_i18n:getText("action_spsConnectPipe")
    elseif state == "disconnectOnly" then
        return g_i18n:getText("action_spsDisconnectPipe")
    elseif state == "disconnectOrOpenValve" then
        return g_i18n:getText("action_spsDisconnectOrOpenValve")
    elseif state == "closeClamp" then
        return g_i18n:getText("action_spsCloseClamp")
    elseif state == "openClamp" then
        return g_i18n:getText("action_spsOpenClamp")
    elseif state == "openValve" then
        return g_i18n:getText("action_spsOpenValve")   -- [SPS 1.0.2.0] pipe mode, nothing connected
    elseif state == "closeValve" then
        -- [SPS 1.0.1.8] valve open but a running pump is not moving slurry: say why on the prompt
        local txt = g_i18n:getText("action_spsCloseValve")
        if self.vehicle ~= nil and SPSConduitHUDExtension ~= nil and SPSConduitHUDExtension.getStopReasonFor ~= nil then
            local stop = SPSConduitHUDExtension.getStopReasonFor(self.vehicle)
            if stop ~= nil then
                txt = txt .. " (" .. g_i18n:getText(stop) .. ")"
            end
        end
        return txt
    end
    return ""
end