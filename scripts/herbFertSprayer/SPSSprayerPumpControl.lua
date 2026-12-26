-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
-- Version: 1.0.0.9

-- SPSSprayerPumpControl.lua
-- Outside control node activatable for sprayer vehicles.
-- Handles the full interaction sequence:
--   1. N (SPS_TOGGLE_ANIMATION_SPRAYER) — open/close cover / door (if loadAnimation defined)
--   2. R (ACTIVATE_OBJECT)              — connect / disconnect pipe
--   3. B (SPS_TOGGLE_PUMP)             — start / stop flow (valve toggle)
--   4. Y (SPS_TOGGLE_DIRECTION)        — set load / set unload direction

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSSprayerPumpControl 1.0.0.9.8 loaded") end

SPSSprayerPumpControl = {}
SPSSprayerPumpControl.__index = SPSSprayerPumpControl

-- [SPS] Debug gate lives in scripts/SPSDebugConfig.lua (channel "SPSSprayerPumpControl").
local function log(fmt, ...)
    if SPSDebugConfig == nil or not SPSDebugConfig.isOn("SPSSprayerPumpControl") then return end
    if select("#", ...) > 0 then
        print("[SPS SPR CTRL] " .. string.format(fmt, ...))
    else
        print("[SPS SPR CTRL] " .. tostring(fmt))
    end
end

-- [SPS] Read the vehicle's current cover state for trace lines (or "no-cover").
local function coverStateOf(obj)
    if obj ~= nil and obj.spec_cover ~= nil then
        return tostring(obj.spec_cover.state)
    end
    return "no-cover"
end

SPSSprayerPumpControl.HOLD_THRESHOLD = 0.8  -- seconds to register a hold (mirrors SPSChainActivatable)

function SPSSprayerPumpControl.new(object, node, radius)
    local self      = setmetatable({}, SPSSprayerPumpControl)
    self.object     = object
    self.node       = node
    self.radius     = radius or 1.5
    self.activateText = ""
    self._eventIds  = {}
    self._holdTime  = 0
    self._isHolding = false
    self._longFired = false
    return self
end

function SPSSprayerPumpControl:delete()
    if g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        g_currentMission.activatableObjectsSystem:removeActivatable(self)
    end
end

-- ---------------------------------------------------------------------------
-- ActivatableObjectsSystem interface
-- ---------------------------------------------------------------------------
function SPSSprayerPumpControl:getIsActivatable()
    if SPSAccess ~= nil and not SPSAccess.localCanUse(self.object) then return false end   -- [SPS 1.0.1.8] farm permission
    if g_localPlayer == nil then return false end
    if self.node == nil or self.node == 0 or not entityExists(self.node) then return false end
    if g_slurryPipeManager == nil or not g_slurryPipeManager:isSprayerVehicleRegistered(self.object) then
        if self._dbgReason ~= "notRegistered" then
            self._dbgReason = "notRegistered"
            log("getIsActivatable: FALSE — sprayer not registered (%s)", tostring(self.object and self.object.configFileName))
        end
        return false
    end

    -- AI guard: hide activatable when the sprayer's root is AI-driven.
    if SlurryPipeSystemOverride ~= nil and SlurryPipeSystemOverride.isAIControlled(self.object) then
        if self._dbgReason ~= "ai" then self._dbgReason = "ai"; log("getIsActivatable: FALSE — AI controlled") end
        return false
    end

    -- Block when player is in cab
    local root = self.object:getRootVehicle()
    if root ~= nil and root:getIsActiveForInput(true) then
        if self._dbgReason ~= "inCab" then self._dbgReason = "inCab"; log("getIsActivatable: FALSE — player in cab") end
        return false
    end

    -- Within radius
    local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
    local cx, cy, cz = getWorldTranslation(self.node)
    local dist = MathUtil.vector3Length(px - cx, py - cy, pz - cz)
    if dist > self.radius then
        if self._dbgReason ~= "radius" then
            self._dbgReason = "radius"
            log("getIsActivatable: FALSE — out of radius dist=%.2f radius=%.2f", dist, self.radius)
        end
        return false
    end

    -- Activatable when arcs overlap OR pipe already connected
    local coupling = self:_getCoupling()
    if coupling == nil then
        if self._dbgReason ~= "noCoupling" then self._dbgReason = "noCoupling"; log("getIsActivatable: FALSE — no coupling") end
        return false
    end
    -- [SPS 1.0.2.3] pipe mode, a pipe on the fitting: its hand valve is on R here (pipe on, nothing connected yet too)
    if self:_handValveOnR(coupling) then return true end
    if coupling.isConnected then
        if self._dbgReason ~= "connected" then
            self._dbgReason = "connected"
            log("getIsActivatable: TRUE — connected (dist=%.2f id=%s)", dist, tostring(coupling.id))
        end
        return true
    end
    local overlap = g_slurryPipeManager:findOverlappingSprayerCoupler(coupling)
    if self._dbgReason ~= ("overlap=" .. tostring(overlap ~= nil)) then
        self._dbgReason = "overlap=" .. tostring(overlap ~= nil)
        log("getIsActivatable: overlap=%s dist=%.2f radius=%.2f couplingId=%s",
            tostring(overlap ~= nil), dist, self.radius, tostring(coupling.id))
    end
    -- Active whether the arc overlaps (short press = connect) or is empty
    -- (hold = add IBC). Player is at the coupler with an unconnected coupling.
    -- With no connect partner, only surface the key when the sprayer holds liquid to
    -- offload — an empty tank shows no Add IBC key.
    -- [SPS 1.0.2.0] A sprayer with a loadAnimation (door / cover) must always offer X to open it,
    -- even empty with nothing in range: the door has to be open BEFORE anything can be connected.
    if coupling.loadAnimationName ~= nil then
        return true
    end
    if overlap == nil then
        local level = (self.object.getFillUnitFillLevel ~= nil)
            and (self.object:getFillUnitFillLevel(coupling.fillUnitIndex) or 0) or 0
        if level <= 0 then
            if self._dbgReason ~= "empty" then
                self._dbgReason = "empty"
                log("getIsActivatable: FALSE — sprayer empty, no add IBC (id=%s)", tostring(coupling.id))
            end
            return false
        end
    end
    return true
end

function SPSSprayerPumpControl:getDistance(posX, posY, posZ)
    if self.node == nil or self.node == 0 or not entityExists(self.node) then return math.huge end
    local cx, cy, cz = getWorldTranslation(self.node)
    return MathUtil.vector3Length(posX - cx, posY - cy, posZ - cz)
end

function SPSSprayerPumpControl:activate()
end

function SPSSprayerPumpControl:deactivate()
end

function SPSSprayerPumpControl:update(dt)
    if self._eventIds == nil then return end
    local coupling = self:_getCoupling()
    if coupling == nil then return end

    local connected   = coupling.isConnected
    local hasLoadAnim = coupling.loadAnimationName ~= nil
    local animPlayed  = coupling.loadAnimPlayed == true

    -- SPS_TOGGLE_ANIMATION_SPRAYER (N): only when NOT connected and has a load animation
    if self._eventIds.anim ~= nil then
        local visible = not connected and hasLoadAnim
        g_inputBinding:setActionEventTextVisibility(self._eventIds.anim, visible)
        if visible then
            local txt = animPlayed
                and g_i18n:getText("action_sprayerCoverOpen")
                or  g_i18n:getText("action_sprayerCoverClosed")
            g_inputBinding:setActionEventText(self._eventIds.anim, txt)
        end
    end

    -- ACTIVATE_OBJECT (R): tap = connect/disconnect, hold = add IBC (arc empty)
    -- [SPS 1.0.2.3] pipe mode with a pipe on the fitting: R is the fitting's hand valve instead
    if self._eventIds.activate ~= nil and self:_handValveOnR(coupling) then
        g_inputBinding:setActionEventTextVisibility(self._eventIds.activate, true)
        g_inputBinding:setActionEventText(self._eventIds.activate,
            g_i18n:getText(coupling.ballValveOpen and "action_spsFittingValveClose" or "action_spsFittingValveOpen"))
    elseif self._eventIds.activate ~= nil then
        local coverOk    = (not hasLoadAnim) or animPlayed
        local overlap    = (not connected) and g_slurryPipeManager:findOverlappingSprayerCoupler(coupling) or nil
        local canConnect = not connected and coverOk and overlap ~= nil
        local hasFill    = (self.object.getFillUnitFillLevel ~= nil)
            and (self.object:getFillUnitFillLevel(coupling.fillUnitIndex) or 0) > 0 or false
        local canAddIbc  = not connected and coverOk and overlap == nil and hasFill
        local visible = connected or canConnect or canAddIbc
        g_inputBinding:setActionEventTextVisibility(self._eventIds.activate, visible)
        if visible then
            -- [SPS 1.0.0.9.8] Compartment readout removed from the keybind text
            -- (user preference: no fillType/litres in the prompt). Targeting
            -- the right tank is handled by player-nearest coupler selection in
            -- findOverlappingSprayerCoupler instead.
            local txt
            if connected then
                txt = g_i18n:getText("action_spsDisconnectPipe")
            elseif canConnect then
                txt = g_i18n:getText("action_spsConnectPipe")
            else
                txt = g_i18n:getText("action_spsAddIbc")
            end
            g_inputBinding:setActionEventText(self._eventIds.activate, txt)
        end
    end

    -- Long-press (hold R) fires _onLongHold once per hold.
    if self._isHolding and not self._longFired then
        self._holdTime = self._holdTime + dt * 0.001
        if self._holdTime >= SPSSprayerPumpControl.HOLD_THRESHOLD then
            self._longFired = true
            self:_onLongHold()
        end
    end

    -- SPS_TOGGLE_ANIMATION: shared-node walk-up animation (chem bowl): fold out / fold in text.
    -- Hidden until the door (loadAnimation) is fully open; stays while the bowl is out so it can go back in.
    if self._eventIds.station ~= nil then
        local aca = self:_stationAnimControl()
        if aca ~= nil then
            local show = aca:_isOut()
            if not show then
                if not hasLoadAnim then
                    show = true
                elseif animPlayed and self.object.getAnimationTime ~= nil then
                    local v = self.object
                    local shutting = v.getIsAnimationPlaying ~= nil and v:getIsAnimationPlaying(coupling.loadAnimationName)
                        and v.getAnimationSpeed ~= nil and (v:getAnimationSpeed(coupling.loadAnimationName) or 0) < 0
                    show = not shutting and (v:getAnimationTime(coupling.loadAnimationName) or 0) >= 0.99
                end
            end
            g_inputBinding:setActionEventTextVisibility(self._eventIds.station, show)
            if show then g_inputBinding:setActionEventText(self._eventIds.station, aca:_buildText()) end
        end
    end

    -- [SPS CHEM 2026-11-07] Wash out (Left Ctrl+W): shown while Chem Mixing is on; the text follows the cycle
    if self._eventIds.wash ~= nil then
        local show = SPSChemMix ~= nil and SPSChemMix.isOn() and SPSChemWashout ~= nil
        g_inputBinding:setActionEventTextVisibility(self._eventIds.wash, show)
        if show then g_inputBinding:setActionEventText(self._eventIds.wash, SPSChemWashout.actionText(self.object)) end
    end

    -- SPS_TOGGLE_PUMP (B): start/stop flow — only when connected
    if self._eventIds.pump ~= nil then
        g_inputBinding:setActionEventTextVisibility(self._eventIds.pump, connected)
        if connected then
            local state = g_slurryPipeManager:getSprayerObjectState(self.object)
            if state ~= nil then
                local txt = state.valveOpen
                    and g_i18n:getText("action_sprayerFlowOn")
                    or  g_i18n:getText("action_sprayerFlowOff")
                g_inputBinding:setActionEventText(self._eventIds.pump, txt)
            end
        end
    end

    if self._eventIds.mix ~= nil then
        local show = SPSChemMix ~= nil and SPSChemMix.isOn()
        g_inputBinding:setActionEventActive(self._eventIds.mix, show)
        g_inputBinding:setActionEventTextVisibility(self._eventIds.mix, show)
    end

    -- [SPS 1.0.2.1] "Fill to" amount: only while connected and set to LOAD
    if self._eventIds.target ~= nil then
        local st   = connected and g_slurryPipeManager:getSprayerObjectState(self.object) or nil
        local show = st ~= nil and st.direction == SPS_SPRAYER_DIRECTION_FILL
        -- [SPS 2026-12-12] not loading by pipe, chem bowl open: the same two keys set the CHEMICAL DOSE (coupler id 255)
        self._targetId = 0
        if not show and self:_chemDoseMode() then
            show = true
            self._targetId = SlurryPipeManager.FILL_TARGET_CHEM
        end
        g_inputBinding:setActionEventActive(self._eventIds.target, show)
        g_inputBinding:setActionEventTextVisibility(self._eventIds.target, show)
        if show then g_inputBinding:setActionEventText(self._eventIds.target, g_slurryPipeManager:fillTargetText(self.object, self._targetId)) end
        if self._eventIds.targetType ~= nil then
            g_inputBinding:setActionEventActive(self._eventIds.targetType, show)
            g_inputBinding:setActionEventTextVisibility(self._eventIds.targetType, show)
        end
    end

    -- SPS_TOGGLE_DIRECTION (Y): load/unload — only when connected
    if self._eventIds.dir ~= nil then
        g_inputBinding:setActionEventTextVisibility(self._eventIds.dir, connected)
        if connected then
            local state = g_slurryPipeManager:getSprayerObjectState(self.object)
            if state ~= nil then
                local txt = state.direction == SPS_SPRAYER_DIRECTION_FILL
                    and g_i18n:getText("action_sprayerDirLoad")
                    or  g_i18n:getText("action_sprayerDirUnload")
                -- [SPS CHEM 2026-11-06] loading the rinse tank
                if state.direction == SPS_SPRAYER_DIRECTION_FILL and SPSChemWashout ~= nil
                and SPSChemWashout.isRinseTarget(self.object) and g_i18n:hasText("action_sprayerDirLoadRinse") then
                    txt = g_i18n:getText("action_sprayerDirLoadRinse")
                end
                g_inputBinding:setActionEventText(self._eventIds.dir, txt)
            end
        end
    end

    -- [SPS 1.0.2.2 IC] a click point of this sprayer does the job (and this player's Interactive Control is on): the
    -- key stays, its line in the help menu goes (William 2026-12-13)
    if SPSInteractiveControl ~= nil and SPSInteractiveControl.owns ~= nil then
        for key, icName in pairs(SPSSprayerPumpControl.IC_FOR_EVENT) do
            local id = self._eventIds[key]
            if id ~= nil and SPSInteractiveControl.owns(self.object, icName) then
                g_inputBinding:setActionEventTextVisibility(id, false)
            end
        end
    end
end

-- event key of self._eventIds -> the Interactive Control function that replaces its prompt
SPSSprayerPumpControl.IC_FOR_EVENT = {
    anim    = "SPS_TOGGLE_ANIMATION_SPRAYER",
    station = "SPS_TOGGLE_ANIMATION_CONTROL",
    activate = "SPS_SPRAYER_IBC",
    wash    = "SPS_SPRAYER_WASHOUT",
    pump    = "SPS_SPRAYER_FLOW",
    mix     = "SPS_SPRAYER_MIX_CALC",
    dir     = "SPS_SPRAYER_DIRECTION",
}

function SPSSprayerPumpControl:run()
end

function SPSSprayerPumpControl:registerCustomInput(inputContext)
    self._eventIds = {}
    self._holdTime  = 0
    self._isHolding = false
    self._longFired = false

    -- [SPS 1.0.2.0] N by default (was X; the bowl's walk-up animation is on X). Own action, not the base
    -- TOGGLE_COVER: on foot other mods hold N with disableConflictingBindings (FS25_TakeSingleObjects ADD_OBJECTS),
    -- so players need to be able to rebind the door on its own.
    local _, animId = g_inputBinding:registerActionEvent(
        InputAction.SPS_TOGGLE_ANIMATION_SPRAYER, self,
        function(target, actionName, inputValue, callbackState, isAnalog)
            if inputValue > 0 then target:_onAnimToggle() end
        end,
        false, true, false, true, nil, true, false
    )
    if animId ~= nil then
        g_inputBinding:setActionEventText(animId, g_i18n:getText("input_SPS_TOGGLE_ANIMATION_SPRAYER"))
        g_inputBinding:setActionEventTextPriority(animId, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(animId, false)
        self._eventIds.anim = animId
    end

    -- R — tap: connect / disconnect pipe ; hold: add empty IBC (arc empty)
    local _, actId = g_inputBinding:registerActionEvent(
        InputAction.ACTIVATE_OBJECT, self, self._onActivateInput,
        true, true, false, true, nil, true, false
    )
    if actId ~= nil then
        g_inputBinding:setActionEventText(actId, g_i18n:getText("action_spsConnectPipe"))
        g_inputBinding:setActionEventTextPriority(actId, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(actId, false)
        self._eventIds.activate = actId
    end

    -- B — start / stop flow
    local _, pumpId = g_inputBinding:registerActionEvent(
        InputAction.SPS_TOGGLE_PUMP, self,
        function(target, actionName, inputValue, callbackState, isAnalog)
            if inputValue > 0 then target:_onFlow() end
        end,
        false, true, false, true, nil, true, false
    )
    if pumpId ~= nil then
        g_inputBinding:setActionEventText(pumpId, g_i18n:getText("input_SPS_TOGGLE_PUMP_SPRAYER"))
        g_inputBinding:setActionEventTextPriority(pumpId, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(pumpId, false)
        self._eventIds.pump = pumpId
    end

    -- Y — load / unload direction
    local _, dirId = g_inputBinding:registerActionEvent(
        InputAction.SPS_TOGGLE_DIRECTION, self,
        function(target, actionName, inputValue, callbackState, isAnalog)
            if inputValue > 0 then target:_onDirection() end
        end,
        false, true, false, true, nil, true, false
    )
    if dirId ~= nil then
        g_inputBinding:setActionEventText(dirId, g_i18n:getText("input_SPS_TOGGLE_DIRECTION_SPRAYER"))
        g_inputBinding:setActionEventTextPriority(dirId, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(dirId, false)
        self._eventIds.dir = dirId
    end

    -- [SPS 2026-12-12] Mix calculator (SPSMixDialog): shown while Chem Mixing is on
    if InputAction.SPS_MIX_CALC ~= nil and SPSMixDialog ~= nil then
        local _, mixId = g_inputBinding:registerActionEvent(
            InputAction.SPS_MIX_CALC, self,
            function(target, actionName, inputValue, callbackState, isAnalog)
                if inputValue > 0 then SPSMixDialog.show(target.object) end
            end,
            false, true, false, true, nil, true, false
        )
        if mixId ~= nil then
            local key = "action_spsMixCalc"
            g_inputBinding:setActionEventText(mixId, g_i18n:hasText(key) and g_i18n:getText(key) or "Mix calculator")
            g_inputBinding:setActionEventTextPriority(mixId, GS_PRIO_NORMAL)
            g_inputBinding:setActionEventTextVisibility(mixId, false)
            self._eventIds.mix = mixId
        end
    end

    -- [SPS 1.0.2.1] "Fill to" amount (SPSM_FillTarget): one key steps the set amounts, one opens the number box
    if InputAction.SPS_FILL_TARGET ~= nil and g_slurryPipeManager ~= nil and g_slurryPipeManager.requestFillTarget ~= nil then
        local _, tgtId = g_inputBinding:registerActionEvent(
            InputAction.SPS_FILL_TARGET, self,
            function(target, actionName, inputValue, callbackState, isAnalog)
                if inputValue > 0 then
                    local m = g_slurryPipeManager
                    local id = target._targetId or 0
                    m:requestFillTarget(target.object, id, m:fillTargetNextPreset(target.object, id))
                end
            end,
            false, true, false, true, nil, true, false
        )
        if tgtId ~= nil then
            g_inputBinding:setActionEventTextPriority(tgtId, GS_PRIO_HIGH)
            g_inputBinding:setActionEventTextVisibility(tgtId, false)
            self._eventIds.target = tgtId
        end
        local _, typeId = g_inputBinding:registerActionEvent(
            InputAction.SPS_FILL_TARGET_TYPE, self,
            function(target, actionName, inputValue, callbackState, isAnalog)
                if inputValue > 0 then g_slurryPipeManager:fillTargetAskAmount(target.object, target._targetId or 0) end
            end,
            false, true, false, true, nil, true, false
        )
        if typeId ~= nil then
            g_inputBinding:setActionEventText(typeId, g_i18n:getText("action_spsFillTargetType"))
            g_inputBinding:setActionEventTextPriority(typeId, GS_PRIO_NORMAL)
            g_inputBinding:setActionEventTextVisibility(typeId, false)
            self._eventIds.targetType = typeId
        end
    end

    -- [SPS CHEM 2026-11-07] Wash out on foot (William: a sprayer with no water on board washes out at a washout
    -- station from the control node): the same key and the same checks as in the cab.
    if InputAction.SPS_CHEM_WASHOUT ~= nil and SPSChemMix ~= nil and SPSChemWashout ~= nil
    and SPSChemMix.isChemSprayer ~= nil and SPSChemMix.isChemSprayer(self.object) then
        local _, washId = g_inputBinding:registerActionEvent(
            InputAction.SPS_CHEM_WASHOUT, self,
            function(target, actionName, inputValue, callbackState, isAnalog)
                if inputValue > 0 and SPSChemWashout.actionEventWashout ~= nil then
                    SPSChemWashout.actionEventWashout(target.object)
                end
            end,
            false, true, false, true, nil, true, false
        )
        if washId ~= nil then
            g_inputBinding:setActionEventText(washId, SPSChemWashout.actionText(self.object))
            g_inputBinding:setActionEventTextPriority(washId, GS_PRIO_VERY_HIGH)
            g_inputBinding:setActionEventTextVisibility(washId, false)
            self._eventIds.wash = washId
        end
    end

    -- [SPS 1.0.2.0] Walk-up animation controls that share this node (UX5201 chem bowl) ride on this
    -- prompt: SPS_TOGGLE_ANIMATION. One key, so the first control with a valid animation is used.
    local aca = self:_stationAnimControl()
    if aca ~= nil then
        local _, stId = g_inputBinding:registerActionEvent(
            InputAction.SPS_TOGGLE_ANIMATION, self,
            function(target, actionName, inputValue, callbackState, isAnalog)
                if inputValue > 0 then
                    local a = target:_stationAnimControl()
                    if a ~= nil then a:_onToggle() end
                end
            end,
            false, true, false, true, nil, true, false
        )
        if stId ~= nil then
            g_inputBinding:setActionEventText(stId, aca:_buildText())
            g_inputBinding:setActionEventTextPriority(stId, GS_PRIO_VERY_HIGH)
            g_inputBinding:setActionEventTextVisibility(stId, true)
            self._eventIds.station = stId
        end
    end
end

function SPSSprayerPumpControl:_stationAnimControl()
    for _, aca in ipairs(self.stationAnimControls or {}) do
        if aca:_hasAnimation() then return aca end
    end
    return nil
end

function SPSSprayerPumpControl:removeCustomInput()
    if self._eventIds ~= nil then
        for _, id in pairs(self._eventIds) do
            g_inputBinding:removeActionEvent(id)
        end
        self._eventIds = {}
    end
end

-- ---------------------------------------------------------------------------
-- Action handlers
-- ---------------------------------------------------------------------------
function SPSSprayerPumpControl:_onAnimToggle()
    local coupling = self:_getCoupling()
    if coupling == nil or coupling.loadAnimationName == nil then return end
    if coupling.isConnected then return end
    if self.object.playAnimation == nil then return end

    if not coupling.loadAnimPlayed then
        self.object:playAnimation(coupling.loadAnimationName, 1)
        coupling.loadAnimPlayed = true
        log("_onAnimToggle: open cover anim=%s", tostring(coupling.loadAnimationName))
    else
        -- [SPS CHEM 2026-11-06] a pipe end still plugged into the coupler (connected or not - a hose whose other
        -- end found nothing) keeps the door open, the same as the bowl being out
        if coupling.physPipe ~= nil then
            local txt = g_i18n:hasText("warning_spsDoorPipe") and g_i18n:getText("warning_spsDoorPipe") or "Take the pipe off before closing the door"
            g_currentMission:showBlinkingWarning(txt, 2000)
            log("_onAnimToggle: close BLOCKED - a pipe is plugged into coupling id=%s", tostring(coupling.id))
            return
        end
        -- [SPS 1.0.2.0] a walk-up animation marked lockLoadAnimation (UX5201 chem bowl) must be put away first
        local vEntry = g_slurryPipeManager ~= nil and g_slurryPipeManager:getSprayerVehicleEntry(self.object) or nil
        for _, aca in ipairs(vEntry ~= nil and vEntry.animationControlActivatables or {}) do
            if aca.locksLoadAnimation and aca:_isOut() then
                local txt = aca.lockWarning
                if txt ~= nil and g_i18n:hasText(txt) then txt = g_i18n:getText(txt) end
                g_currentMission:showBlinkingWarning(txt or "Put that away before closing", 2000)
                log("_onAnimToggle: close BLOCKED - %s is out", tostring(aca.animName))
                return
            end
        end
        self.object:playAnimation(coupling.loadAnimationName, -1)
        coupling.loadAnimPlayed = false
        log("_onAnimToggle: close cover anim=%s", tostring(coupling.loadAnimationName))
    end
    -- [SPS 1.0.2.0] the base-game cover follows the SPS door (UX5201: toggleCover = the ladder). setCoverState
    -- sends its own SetCoverStateEvent; it is a no-op when the cover is already in that state.
    local cSpec = self.object.spec_cover
    if cSpec ~= nil and cSpec.hasCovers and self.object.setCoverState ~= nil then
        self.object:setCoverState(coupling.loadAnimPlayed and 1 or 0)
    end
end

function SPSSprayerPumpControl:_onActivateInput(actionName, inputValue, callbackState, isAnalog)
    if inputValue > 0 then
        self._isHolding = true
        self._holdTime  = 0
        self._longFired = false
    else
        if self._isHolding and not self._longFired then self:_onActivate() end
        self._isHolding = false
        self._holdTime  = 0
        self._longFired = false
    end
end

-- Hold R at an EMPTY coupler arc: spawn a fresh empty IBC on the pipe end and
-- connect. Mirrors the slurry chain's "hold R adds docking station". When two
-- arcs cross, a short press connects instead — no spawn (guarded below).
function SPSSprayerPumpControl:_onLongHold()
    local coupling = self:_getCoupling()
    if coupling == nil or coupling.isConnected then return end
    if self:_handValveOnR(coupling) then return end   -- [SPS 1.0.2.3]
    if g_slurryPipeManager == nil then return end
    if g_slurryPipeManager:findOverlappingSprayerCoupler(coupling) ~= nil then return end
    if coupling.loadAnimationName ~= nil and not coupling.loadAnimPlayed then
        log("_onLongHold: cover not open, add IBC blocked")
        return
    end
    log("_onLongHold: spawn + connect empty IBC (coupling id=%s)", tostring(coupling.id))
    g_slurryPipeManager:spawnAndConnectIBC(self.object, coupling)
end

function SPSSprayerPumpControl:_onActivate()
    local coupling = self:_getCoupling()
    if coupling == nil then log("_onActivate: no coupling"); return end

    -- [SPS 1.0.2.3] pipe mode, a pipe on the fitting: R works its hand valve (SPSM_SiloFill)
    if self:_handValveOnR(coupling) then
        if SPSSiloValveEvent ~= nil then SPSSiloValveEvent.sendRequest(self.object, coupling.id, not coupling.ballValveOpen) end
        return
    end

    if coupling.isConnected then
        log("_onActivate: disconnect id=%s cover=%s", tostring(coupling.id), coverStateOf(self.object))
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onSprayerCouplerDisconnect(self.object, coupling)
        end
    else
        -- Block connect if cover animation has not been played
        if coupling.loadAnimationName ~= nil and not coupling.loadAnimPlayed then
            log("_onActivate: cover not open, connect blocked")
            return
        end
        log("_onActivate: connect id=%s cover=%s", tostring(coupling.id), coverStateOf(self.object))
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onSprayerCouplerConnect(self.object, coupling)
        end
    end
end

function SPSSprayerPumpControl:_onFlow()
    log("_onFlow: toggle valve cover=%s", coverStateOf(self.object))
    if g_slurryPipeManager ~= nil then
        -- [SPS 2026-12-12] valve panel (SPSValvePanel, MANUAL mode): opening needs the levers on the chart position
        local st0 = g_slurryPipeManager:getSprayerObjectState(self.object)
        if SPSValvePanel ~= nil and st0 ~= nil and not st0.valveOpen then
            local job = "EMPTY"
            if st0.direction == SPS_SPRAYER_DIRECTION_FILL then
                job = (SPSChemWashout ~= nil and SPSChemWashout.isRinseTarget(self.object)) and "RINSEFILL" or "FILL"
            end
            local ok, text = SPSValvePanel.allows(self.object, job)
            if not ok then SPSValvePanel.warn(text) return end
        end
        g_slurryPipeManager:onSprayerToggleValve(self.object)
        local st = g_slurryPipeManager:getSprayerObjectState(self.object)
        if st ~= nil then
            log("_onFlow: after -> pumpRunning=%s valveOpen=%s direction=%s",
                tostring(st.pumpRunning), tostring(st.valveOpen), tostring(st.direction))
        end
    end
end

function SPSSprayerPumpControl:_onDirection()
    log("_onDirection: toggle direction cover=%s", coverStateOf(self.object))
    if g_slurryPipeManager ~= nil then
        g_slurryPipeManager:onSprayerToggleDirection(self.object)
        local st = g_slurryPipeManager:getSprayerObjectState(self.object)
        if st ~= nil then
            log("_onDirection: after -> direction=%s (0=FILL 1=DISCHARGE)", tostring(st.direction))
        end
    end
end

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.3] The fitting's hand valve is on R at this control spot: pipe mode, a physical pipe on a fitting with a
-- handle (coupling.manualValve), and no Interactive Control click point doing that job for this player.
function SPSSprayerPumpControl:_handValveOnR(coupling)
    local mgr = g_slurryPipeManager
    if mgr == nil or coupling == nil or mgr.siloValveShown == nil or not mgr:siloValveShown(coupling) then return false end
    if SPSInteractiveControl ~= nil and SPSInteractiveControl.owns ~= nil
       and SPSInteractiveControl.owns(self.object, "SPS_SILO_VALVE", coupling.id) then return false end
    return true
end

function SPSSprayerPumpControl:_getCoupling()
    if g_slurryPipeManager == nil then return nil end
    local entry = g_slurryPipeManager:getSprayerVehicleEntry(self.object)
    if entry == nil or #entry.couplings == 0 then return nil end
    -- NOTE: only ever returns couplings[1]. If a sprayer defines >1 coupling,
    -- couplings 2..n are unreachable from this control. Logged once on change.
    if self._dbgCplCount ~= #entry.couplings then
        self._dbgCplCount = #entry.couplings
        log("_getCoupling: %d coupling(s) present; using couplings[1] (id=%s)",
            #entry.couplings, tostring(entry.couplings[1] and entry.couplings[1].id))
    end
    return entry.couplings[1]
end
-- [SPS 2026-12-12] the "Fill to" keys act as the chemical dose: Chem Mixing on, the sprayer has a chem station with a
-- cover animation, and that cover is open
function SPSSprayerPumpControl:_chemDoseMode()
    if SPSChemStation == nil or not SPSChemStation.isOn() or SlurryPipeManager.FILL_TARGET_CHEM == nil then return false end
    local m = g_slurryPipeManager
    local entry = m ~= nil and m.getSprayerVehicleEntry ~= nil and m:getSprayerVehicleEntry(self.object) or nil
    if entry == nil or entry.chemStation == nil or entry.chemStation.bowlAnim == nil then return false end
    return SPSChemStation.bowlIsOut(entry)
end
