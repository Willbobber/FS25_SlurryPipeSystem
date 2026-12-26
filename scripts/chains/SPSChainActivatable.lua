-- FS25_SlurryPipeSystem 
-- Author: Oscar Mods 
-- Version: 1.0.0.8

-- SPSChainActivatable.lua
-- FS25_SlurryPipeSystem

SPSChainActivatable = {}
SPSChainActivatable.__index = SPSChainActivatable

SPSChainActivatable.ACTIVATE_RADIUS = 1.5
SPSChainActivatable.HOLD_THRESHOLD  = 0.8

-- ---------------------------------------------------------------------------
-- Debug logging
-- Flip SPSChainActivatable.DEBUG to true to print [SPS SPCA] trace lines from
-- every key part of this script; set it to false to silence all logging here.
--
-- SPSChainActivatable.log(fmt, ...) checks the flag BEFORE doing any
-- string.format work, and callers pass the format + arguments through (they do
-- not pre-format the string). That means when DEBUG is false there is no string
-- allocation, so the helper is cheap. Per-frame functions (getIsActivatable,
-- update, _getState) are intentionally NOT logged to avoid frame spam.
-- ---------------------------------------------------------------------------
SPSChainActivatable.DEBUG = false
if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSChainActivatable 1.0.0.9.30 loaded") end

function SPSChainActivatable.log(fmt, ...)
    if not SPSChainActivatable.DEBUG then return end
    if select("#", ...) > 0 then
        print("[SPS SPCA] " .. string.format(fmt, ...))
    else
        print("[SPS SPCA] " .. tostring(fmt))
    end
end

function SPSChainActivatable.new(chain, arcIndex, coupling)
    local self          = setmetatable({}, SPSChainActivatable)
    self.chain          = chain
    self.arcIndex       = arcIndex   -- 0 = anchor, N = locked segment end
    self.coupling       = coupling   -- only set for arcIndex == 0
    self.activateText   = ""
    self._holdTime      = 0
    self._isHolding     = false
    self._longFired     = false
    self._actionEventId = nil
    self.isEndActivatable = false  -- true = detNode01 (end of pipe), false = pipeRoot (start of pipe)
    SPSChainActivatable.log("new: created — arcIndex=%s coupling=%s", tostring(arcIndex), tostring(coupling ~= nil))
    return self
end

function SPSChainActivatable:delete()
    SPSChainActivatable.log("delete: removing activatable — arcIndex=%s isEnd=%s",
        tostring(self.arcIndex), tostring(self.isEndActivatable))
    if g_currentMission ~= nil and g_currentMission.activatableObjectsSystem ~= nil then
        g_currentMission.activatableObjectsSystem:removeActivatable(self)
    end
end

function SPSChainActivatable:getIsActivatable()
    if g_localPlayer == nil then return false end
    if g_slurryPipeManager ~= nil and g_slurryPipeManager.physicalPipesEnabled == true then
        -- [SPS 1.0.1.8] pipe mode: physical pipes only - every drawn-pipe prompt stays off.
        -- [SPS 1.0.2.0] EXCEPT deploy / retract of a deployable store coupling (hatch stores): this anchor prompt is
        -- the only place onCouplingDeploy is reachable, and _physCouplingFree refuses an undeployed coupling, so
        -- without it a hatch store could never take a hose in pipe mode (player report 2026-11-02). Short press is
        -- ignored in pipe mode (see _onShortPress); long press deploys / retracts as in the standard mode.
        if self.arcIndex ~= 0 or self.coupling == nil or not self.coupling.deployable then return false end
        if self.coupling.isConnected or self.coupling.physPipe ~= nil then return false end
        local physState = self:_getState()
        if physState ~= "deployCoupling" and physState ~= "deployedCoupling" then return false end
    end
    local node = self:_getNode()
    if node == nil or node == 0 or not entityExists(node) then return false end
    -- AI guard: hide activatable if either end of this chain (anchor coupling,
    -- any segment chain coupling, or any of their connected partners) is owned
    -- by an AI-driven vehicle. Chain interaction must be player-only.
    if self:_isOnAIVehicle() then return false end
    local px, py, pz = getWorldTranslation(g_localPlayer.rootNode)
    -- Player detection is arc-based: stand inside the relevant coupling's arc.
    -- Anchor (arcIndex 0) uses its own coupling; an open laid-pipe end uses that
    -- segment's terminus arc so the player can stand in it to add another pipe.
    -- A live pipe being walked, the remove (pipeRoot) prompt, and couplings with
    -- no arc geometry all fall back to the existing proximity radius.
    local arcCoupling = nil
    if self.arcIndex == 0 then
        if self.chain == nil or self.chain.liveSegment == nil then
            arcCoupling = self.coupling
        end
    elseif self.isEndActivatable and self.chain ~= nil and self.chain.liveSegment == nil then
        local seg = self.chain.segments[self.arcIndex]
        if seg ~= nil then arcCoupling = seg.chainCoupling end
    end
    local useArc = false
    if arcCoupling ~= nil and g_slurryPipeManager ~= nil then
        local apex, arc1, arc2 = g_slurryPipeManager:_getCouplingArcNodes(arcCoupling)
        if apex ~= nil and arc1 ~= nil and arc2 ~= nil and entityExists(apex) then
            useArc = true
        end
    end
    if useArc then
        if not g_slurryPipeManager:isPointInCouplingArc(arcCoupling, px, pz) then return false end
    else
        local cx, cy, cz = getWorldTranslation(node)
        local radius = SPSChainActivatable.ACTIVATE_RADIUS
        -- Live pipe being walked: the prompt node follows the live end, so use a
        -- generous radius. Applies to the anchor activatable and, on a
        -- free-standing chain, to the last segment's end activatable (which
        -- stands in for the missing anchor activatable's finalise prompt).
        if self.chain ~= nil and self.chain.liveSegment ~= nil
        and (self.arcIndex == 0 or self.isEndActivatable) then
            radius = 3.5
        end
        if MathUtil.vector3Length(px - cx, py - cy, pz - cz) > radius then return false end
    end
    -- Anchor: hide when another coupling arc overlaps (SPSPipeActivatable handles connect)
    -- Skip this when a live pipe is being walked — finalisePipe must show regardless
    -- Skip this when chain has segments — removal must show even if arcs overlap
    local isLaying = self.chain ~= nil and self.chain.liveSegment ~= nil
    local hasSegments = self.chain ~= nil and #self.chain.segments > 0
    if self.arcIndex == 0 and self.coupling ~= nil and g_slurryPipeManager ~= nil and not isLaying and not hasSegments then
        if g_slurryPipeManager:findOverlappingCoupler(self.coupling) ~= nil then return false end
    end
    -- Terminus: hide when live pipe is being walked.
    -- Exception: a free-standing chain (anchorCoupling freed by applyDisconnect)
    -- has no anchor activatable to offer finalise/cancel, so the last locked
    -- segment's end activatable must stay visible to provide it while laying.
    if self.arcIndex > 0 and self.chain ~= nil and self.chain.liveSegment ~= nil then
        local freeStandingFinalise =
            self.isEndActivatable
            and self.chain.anchorCoupling == nil
            and self.chain.segments[self.arcIndex + 1] == nil
        if not freeStandingFinalise then
            return false
        end
    end
    -- End activatable only: hide when a vehicle arc overlaps the chain coupling
    -- (SPSPipeActivatable handles the tanker connect in that case). Skip this
    -- while a live pipe is being walked (free-standing finalise) — the finalise
    -- prompt must stay regardless of nearby couplers.
    if self.isEndActivatable and self.arcIndex > 0 and self.chain ~= nil and g_slurryPipeManager ~= nil
    and self.chain.liveSegment == nil then
        local seg = self.chain.segments[self.arcIndex]
        if seg ~= nil and seg.chainCoupling ~= nil then
            -- Only suppress for overlap check when not already connected
            -- (if connected, we need to show disconnect — don't hide the activatable)
            if not seg.chainCoupling.isConnected then
                if g_slurryPipeManager:findOverlappingCoupler(seg.chainCoupling) ~= nil then return false end
            end
        end
    end
    local state = self:_getState()
    if state == nil then return false end
    return true
end

function SPSChainActivatable:getDistance(posX, posY, posZ)
    local node = self:_getNode()
    if node == nil or node == 0 or not entityExists(node) then return math.huge end
    local cx, cy, cz = getWorldTranslation(node)
    return MathUtil.vector3Length(posX - cx, posY - cy, posZ - cz)
end

function SPSChainActivatable:activate()
    self._holdTime  = 0
    self._isHolding = false
    self._longFired = false
    self.activateText = self:_buildActivateText()
end

function SPSChainActivatable:deactivate()
    self._isHolding = false
    self._holdTime  = 0
    self._longFired = false
end

function SPSChainActivatable:update(dt)
    self.activateText = self:_buildActivateText()
    if self._actionEventId ~= nil then
        g_inputBinding:setActionEventText(self._actionEventId, self.activateText)
    end
    if self._isHolding and not self._longFired then
        self._holdTime = self._holdTime + dt * 0.001
        if self._holdTime >= SPSChainActivatable.HOLD_THRESHOLD then
            self._longFired = true
            self:_onLongPress()
        end
    end
end

function SPSChainActivatable:run()
    self:_onShortPress()
end

function SPSChainActivatable:registerCustomInput(inputContext)
    self._holdTime  = 0
    self._isHolding = false
    self._longFired = false
    local _, id = g_inputBinding:registerActionEvent(
        InputAction.ACTIVATE_OBJECT, self, self._onActivateInput,
        true, true, false, true, nil, true, false)
    if id ~= nil then
        self._actionEventId = id
        g_inputBinding:setActionEventText(id, self:_buildActivateText())
        g_inputBinding:setActionEventTextPriority(id, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventTextVisibility(id, true)
    end
end

function SPSChainActivatable:removeCustomInput()
    if self._actionEventId ~= nil then
        g_inputBinding:removeActionEvent(self._actionEventId)
        self._actionEventId = nil
    end
    self._isHolding = false
    self._holdTime  = 0
    self._longFired = false
end

function SPSChainActivatable:_onActivateInput(actionName, inputValue, callbackState, isAnalog)
    if inputValue > 0 then
        self._isHolding = true
        self._holdTime  = 0
        self._longFired = false
    else
        if self._isHolding and not self._longFired then self:_onShortPress() end
        self._isHolding = false
        self._holdTime  = 0
        self._longFired = false
    end
end

function SPSChainActivatable:_onShortPress()
    -- [SPS 1.0.2.0] pipe mode: the anchor prompt only exists for deploy / retract (long press) - a short press must
    -- never start a drawn pipe ("deployedCoupling" would call onChainStartLaying)
    if g_slurryPipeManager ~= nil and g_slurryPipeManager.physicalPipesEnabled == true then return end
    local state = self:_getState()
    SPSChainActivatable.log("shortPress: arc=%s isEnd=%s state=%s",
        tostring(self.arcIndex), tostring(self.isEndActivatable), tostring(state))
    -- [SPS DIAG] Always-on arc-0 press snapshot: one line settles build identity
    -- AND chain addressability (is the pressed chain the netId-mapped object, how
    -- many chains anchor here, does the coupling carry a placeable ref).
    if SPSChainActivatable.DEBUG and self.arcIndex == 0 and g_slurryPipeManager ~= nil then
        local mgr = g_slurryPipeManager
        local inMap, mapSize, anchoredHere = "no", 0, 0
        if mgr._chainsByNetId ~= nil then
            for id, c in pairs(mgr._chainsByNetId) do
                mapSize = mapSize + 1
                if c == self.chain then inMap = tostring(id) end
            end
        end
        if mgr.pipeChains ~= nil and self.coupling ~= nil then
            for _, c in ipairs(mgr.pipeChains) do
                local a = c.anchorCoupling
                if a ~= nil and (a == self.coupling
                or (a.placeable ~= nil and a.placeable == self.coupling.placeable and a.id == self.coupling.id)) then
                    anchoredHere = anchoredHere + 1
                end
            end
        end
        print(string.format("[SPS DIAG] arc0 press: state=%s hasChain=%s chainNetId=%s inMap=%s mapSize=%d anchoredHere=%d couplingHasPlaceable=%s pipeChains=%d",
            tostring(state), tostring(self.chain ~= nil),
            tostring(self.chain ~= nil and self.chain.netId or nil),
            inMap, mapSize, anchoredHere,
            tostring(self.coupling ~= nil and self.coupling.placeable ~= nil),
            mgr.pipeChains ~= nil and #mgr.pipeChains or -1))
    end
    if state == "layFirstPipe" then
        -- Start laying from anchor coupler
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onChainStartLaying(self.coupling, self)
        end
    elseif state == "deployedCoupling" then
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onChainStartLaying(self.coupling, self)
        end
    elseif state == "finalisePipe" then
        -- Short press: lock only if player has walked at least 0.5m from pipe start
        if self.chain ~= nil and self.chain.liveSegment ~= nil then
            local liveSeg = self.chain.liveSegment
            if liveSeg.startX ~= nil and g_localPlayer ~= nil then
                local px, _, pz = getWorldTranslation(g_localPlayer.rootNode)
                local d = math.sqrt((px - liveSeg.startX)^2 + (pz - liveSeg.startZ)^2)
                if d >= 0.5 then
                    SPSChainActivatable.log("shortPress: finalise — locking live pipe (walked %.2fm, freeStanding=%s)",
                        d, tostring(self.chain.anchorCoupling == nil))
                    self.chain:lockLivePipe()
                else
                    SPSChainActivatable.log("shortPress: finalise refused — pipe too short (%.2fm < 0.5m)", d)
                    if g_currentMission ~= nil then
                        g_currentMission:showBlinkingWarning(g_i18n:getText("warning_spsPipeTooShort"), 1500)
                    end
                end
            end
        end
    elseif state == "layMorePipe" then
        if self.chain ~= nil then
            local lastSeg = self.chain.segments[#self.chain.segments]
            if lastSeg ~= nil and lastSeg.endConnectors ~= nil then
                local ex, ey, ez = getWorldTranslation(lastSeg.endConnectors)
                local _, ery, _  = getWorldRotation(lastSeg.endConnectors)
                SPSChainActivatable.log("shortPress: layMore — starting new live pipe from segment %d (freeStanding=%s)",
                    #self.chain.segments, tostring(self.chain.anchorCoupling == nil))
                self.chain:startLaying(ex, ey, ez, ery)
            end
        end
    elseif state == "removePipeChain" then
        if self.arcIndex == 0 then
            -- Remove all segments
            SPSChainActivatable.log("shortPress: removePipeChain — removing entire chain from anchor")
            -- [SPS MP] Capture the chain BEFORE teardown: removeFromIndex disconnects
            -- the connected chainStart (the anchor bez), and freeChainBindingIfNeeded
            -- then nils BOTH chain.anchorCoupling AND this activatable's self.chain
            -- pointer. Passing self.chain afterwards handed onChainEmpty nil — the
            -- netId was unreachable and the removal never replicated (store first
            -- pipe stayed on the other machine).
            local chain = self.chain
            chain:removeFromIndex(1)
            if g_slurryPipeManager ~= nil then
                g_slurryPipeManager:onChainEmpty(chain, self.coupling)
            end
            self.chain = nil
        else
            -- Remove from this segment onwards
            SPSChainActivatable.log("shortPress: removePipeChain — removing from segment %d onwards", self.arcIndex)
            -- [SPS MP] Same capture (belt & braces — segment-arc pointers are not
            -- nil'd by freeChainBindingIfNeeded, but don't rely on it).
            local chain = self.chain
            chain:removeFromIndex(self.arcIndex)
            -- [SPS MP] If that emptied the chain, finalise it exactly like the
            -- anchor-arc path so removal is replicated (commitChainRemoval) and
            -- the empty chain is cleaned up instead of being orphaned.
            if chain ~= nil and #chain.segments == 0 and g_slurryPipeManager ~= nil then
                g_slurryPipeManager:onChainEmpty(chain, self.coupling)
                self.chain = nil
            end
        end
    elseif state == "dockingStationOpen" or state == "dockingStationClosed" then
        SPSChainActivatable.log("shortPress: removing docking station")
        self.chain:removeDockingStation()
        -- [SPS MP] replicate DS removal to peers (before any empty-chain cleanup nils it)
        if self.chain ~= nil and self.chain.netId ~= nil then
            SPSDockingStationEvent.sendEvent(self.chain.netId, false)
        end
        if #self.chain.segments == 0 and self.arcIndex == 0 then
            if g_slurryPipeManager ~= nil then
                g_slurryPipeManager:onChainEmpty(self.chain, self.coupling)
            end
            self.chain = nil
        end
    elseif state == "connectedValveClosed" or state == "connectedHydraulicValve" then
        SPSChainActivatable.log("shortPress: disconnecting connected chain coupling (state=%s)", tostring(state))
        local seg = self.chain.segments[self.arcIndex]
        if seg ~= nil and seg.chainCoupling ~= nil and g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onCouplerDisconnect(nil, seg.chainCoupling)
        end
    end
end

function SPSChainActivatable:_onLongPress()
    local state = self:_getState()
    SPSChainActivatable.log("longPress: arc=%s isEnd=%s state=%s",
        tostring(self.arcIndex), tostring(self.isEndActivatable), tostring(state))
    if state == "finalisePipe" then
        -- Long press while laying: cancel the live pipe entirely
        if self.chain ~= nil then
            SPSChainActivatable.log("longPress: finalise — cancelling live pipe (freeStanding=%s)",
                tostring(self.chain.anchorCoupling == nil))
            self.chain:cancelLivePipe()
        end
    elseif state == "deployCoupling" then
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onCouplingDeploy(self.coupling)
        end
    elseif state == "deployedCoupling" then
        if g_slurryPipeManager ~= nil then
            g_slurryPipeManager:onCouplingUndeploy(self.coupling)
        end
    elseif state == "layMorePipe" or state == "layFirstPipe" then
        -- Deployable coupling deployed with no chain: long press removes coupling
        if state == "layFirstPipe" and self.coupling ~= nil
        and self.coupling.deployable and self.coupling.isDeployed then
            if g_slurryPipeManager ~= nil then
                g_slurryPipeManager:onCouplingUndeploy(self.coupling)
            end
        -- Non-deployable or chain exists: long press adds docking station
        elseif self.chain ~= nil and self.chain.dockingStation == nil then
            SPSChainActivatable.log("longPress: adding docking station (arc=%s segments=%d)",
                tostring(self.arcIndex), #self.chain.segments)
            self.chain:addDockingStation()
            -- [SPS MP] replicate DS add to peers
            if self.chain.netId ~= nil then
                SPSDockingStationEvent.sendEvent(self.chain.netId, true)
            end
        end
    elseif state == "dockingStationClosed" or state == "dockingStationOpen" then
        -- DS prompt long-press always removes the docking station. Valve state
        -- is auto-controlled by addDockingStation/_removeDockingStation; the
        -- player does not toggle it independently.
        if self.chain ~= nil and self.chain.dockingStation ~= nil then
            self.chain:removeDockingStation()
            -- [SPS MP] replicate DS removal to peers
            if self.chain.netId ~= nil then
                SPSDockingStationEvent.sendEvent(self.chain.netId, false)
            end
        end
    elseif state == "connectedValveClosed" then
        -- Anchor (arcIndex==0) toggles via the chain's last (far-end) segment
        local seg = self.chain.segments[self.arcIndex]
        if seg == nil and self.arcIndex == 0 then
            seg = self.chain.segments[#self.chain.segments]
        end
        if seg ~= nil and seg.chainCoupling ~= nil then
            local cc = seg.chainCoupling
            cc.valveOpen = true
            if cc.connectedPartnerCoupling ~= nil then
                cc.connectedPartnerCoupling.valveOpen = true
            end
            -- Propagate open back to anchor so hasActiveCouplingConnection fires for the vehicle
            if self.chain.anchorCoupling ~= nil then
                self.chain.anchorCoupling.valveOpen = true
                if self.chain.anchorCoupling.connectedPartnerCoupling ~= nil then
                    self.chain.anchorCoupling.connectedPartnerCoupling.valveOpen = true
                end
            end
            -- Play valveAnim forward on every coupling that has one bound (no-ops otherwise)
            if SPSCouplerAnimator ~= nil then
                if cc.valveAnim ~= nil then SPSCouplerAnimator.play(cc.valveAnim, 1) end
                if cc.connectedPartnerCoupling ~= nil and cc.connectedPartnerCoupling.valveAnim ~= nil then
                    SPSCouplerAnimator.play(cc.connectedPartnerCoupling.valveAnim, 1)
                end
                if self.chain.anchorCoupling ~= nil and self.chain.anchorCoupling.valveAnim ~= nil then
                    SPSCouplerAnimator.play(self.chain.anchorCoupling.valveAnim, 1)
                end
                if self.chain.anchorCoupling ~= nil
                and self.chain.anchorCoupling.connectedPartnerCoupling ~= nil
                and self.chain.anchorCoupling.connectedPartnerCoupling.valveAnim ~= nil then
                    SPSCouplerAnimator.play(self.chain.anchorCoupling.connectedPartnerCoupling.valveAnim, 1)
                end
            end
            -- [SPS MP] Replicate: this branch was local-only, so a guest's toggle
            -- never reached the server (flow stayed gated) and a host's toggle never
            -- reached guests. The event carries chain netId+role for exact remote
            -- resolution. On the host also walk the chain to the far end, mirroring
            -- onValveOpen (the event's run() does this for client-initiated toggles).
            if SlurryValveStateEvent ~= nil then
                SlurryValveStateEvent.sendEvent(nil, cc, true)
            end
            if g_server ~= nil and g_slurryPipeManager ~= nil
            and g_slurryPipeManager._propagateValveState ~= nil then
                g_slurryPipeManager:_propagateValveState(cc, true)
            end
        end
    elseif state == "connectedValveOpen" then
        -- Anchor (arcIndex==0) toggles via the chain's last (far-end) segment
        local seg = self.chain.segments[self.arcIndex]
        if seg == nil and self.arcIndex == 0 then
            seg = self.chain.segments[#self.chain.segments]
        end
        if seg ~= nil and seg.chainCoupling ~= nil then
            local cc = seg.chainCoupling
            cc.valveOpen = false
            if cc.connectedPartnerCoupling ~= nil then
                cc.connectedPartnerCoupling.valveOpen = false
                if g_slurryPipeManager ~= nil then
                    local v, _ = g_slurryPipeManager:_findCouplingOwner(cc.connectedPartnerCoupling)
                    if v ~= nil then g_slurryPipeManager:stopFlow(v) end
                end
            end
            -- Propagate close back to anchor to stop the vehicle flow session
            if self.chain.anchorCoupling ~= nil then
                self.chain.anchorCoupling.valveOpen = false
                if self.chain.anchorCoupling.connectedPartnerCoupling ~= nil then
                    self.chain.anchorCoupling.connectedPartnerCoupling.valveOpen = false
                end
                if g_slurryPipeManager ~= nil then
                    local anchorVehicle, _ = g_slurryPipeManager:_findCouplingOwner(self.chain.anchorCoupling)
                    if anchorVehicle ~= nil then g_slurryPipeManager:stopFlow(anchorVehicle) end
                end
            end
            -- Play valveAnim reverse on every coupling that has one bound (no-ops otherwise)
            if SPSCouplerAnimator ~= nil then
                if cc.valveAnim ~= nil then SPSCouplerAnimator.play(cc.valveAnim, -1) end
                if cc.connectedPartnerCoupling ~= nil and cc.connectedPartnerCoupling.valveAnim ~= nil then
                    SPSCouplerAnimator.play(cc.connectedPartnerCoupling.valveAnim, -1)
                end
                if self.chain.anchorCoupling ~= nil and self.chain.anchorCoupling.valveAnim ~= nil then
                    SPSCouplerAnimator.play(self.chain.anchorCoupling.valveAnim, -1)
                end
                if self.chain.anchorCoupling ~= nil
                and self.chain.anchorCoupling.connectedPartnerCoupling ~= nil
                and self.chain.anchorCoupling.connectedPartnerCoupling.valveAnim ~= nil then
                    SPSCouplerAnimator.play(self.chain.anchorCoupling.connectedPartnerCoupling.valveAnim, -1)
                end
            end
            -- [SPS MP] Replicate close (see the open branch above for rationale).
            if SlurryValveStateEvent ~= nil then
                SlurryValveStateEvent.sendEvent(nil, cc, false)
            end
            if g_server ~= nil and g_slurryPipeManager ~= nil
            and g_slurryPipeManager._propagateValveState ~= nil then
                g_slurryPipeManager:_propagateValveState(cc, false)
            end
        end
    end
end

-- AI guard helper: returns true if any coupling reachable from this chain
-- activatable is owned by a vehicle whose root is being driven by AI.
-- Checked endpoints: this activatable's coupling, the chain's anchor coupling,
-- every segment chain coupling, and their connected partner couplings.
function SPSChainActivatable:_isOnAIVehicle()
    if g_slurryPipeManager == nil or SlurryPipeSystemOverride == nil then return false end
    local function ownerIsAI(c)
        if c == nil then return false end
        local v, _ = g_slurryPipeManager:_findCouplingOwner(c)
        return v ~= nil and SlurryPipeSystemOverride.isAIControlled(v)
    end
    if ownerIsAI(self.coupling) then return true end
    if self.chain ~= nil then
        if ownerIsAI(self.chain.anchorCoupling) then return true end
        if self.chain.anchorCoupling ~= nil
        and ownerIsAI(self.chain.anchorCoupling.connectedPartnerCoupling) then
            return true
        end
        if self.chain.segments ~= nil then
            for _, seg in ipairs(self.chain.segments) do
                if seg ~= nil and seg.chainCoupling ~= nil then
                    if ownerIsAI(seg.chainCoupling) then return true end
                    if ownerIsAI(seg.chainCoupling.connectedPartnerCoupling) then return true end
                end
                if seg ~= nil and seg.chainStartCoupling ~= nil then
                    if ownerIsAI(seg.chainStartCoupling) then return true end
                    if ownerIsAI(seg.chainStartCoupling.connectedPartnerCoupling) then return true end
                end
            end
        end
    end
    return false
end

function SPSChainActivatable:_getState()
    -- Anchor (arcIndex == 0)
    if self.arcIndex == 0 then
        -- [SPS MP] Re-resolve the anchored chain from the manager instead of
        -- trusting the cached pointer. Across JIP rebuild generations (and
        -- placeables that register more than once, creating a second generation
        -- of coupling tables) the cached self.chain can be a stale object whose
        -- netId is nil — its removal then never replicates, and _getState offers
        -- "lay first pipe" while a live chain still anchors here (duplicate pipe
        -- on the other machine). Anchors are matched by table identity OR by
        -- (same placeable + same coupling id); when several chains match, the
        -- netId-carrying (network-addressable) one wins.
        if g_slurryPipeManager ~= nil and self.coupling ~= nil
        and g_slurryPipeManager.pipeChains ~= nil then
            local function anchorsMatch(a, b)
                if a == b then return a ~= nil end
                if a == nil or b == nil then return false end
                return a.placeable ~= nil and a.placeable == b.placeable and a.id == b.id
            end
            local best = nil
            local cachedStillExists = false
            for _, c in ipairs(g_slurryPipeManager.pipeChains) do
                if c == self.chain then cachedStillExists = true end
                if anchorsMatch(c.anchorCoupling, self.coupling) then
                    if best == nil or (best.netId == nil and c.netId ~= nil) then
                        best = c
                    end
                end
            end
            if best ~= nil then
                if best ~= self.chain then
                    SPSChainActivatable.log("_getState: arc 0 re-resolved chain (netId=%s, was netId=%s)",
                        tostring(best.netId), tostring(self.chain ~= nil and self.chain.netId or "no chain"))
                    self.chain = best
                end
            elseif self.chain ~= nil and not cachedStillExists then
                SPSChainActivatable.log("_getState: arc 0 dropping stale chain pointer (object no longer managed)")
                self.chain = nil
            end
        end
        -- Deployable coupling not yet deployed — offer deploy (long press)
        if self.coupling ~= nil and self.coupling.deployable and not self.coupling.isDeployed then
            return "deployCoupling"
        end

        if self.coupling ~= nil and self.coupling.isConnected then
            -- Still allow finalise if a live pipe is being walked
            if self.chain == nil or self.chain.liveSegment == nil then
                return nil
            end
        end

        -- [SPS 1.0.2.3] 2026-12-26 lid-linked coupler that is NOT deployable (another mod's sheds: the
        -- player opens the lid himself): no first pipe while the lid is shut or still travelling. The deployable
        -- case keeps its own wait below; a coupler with no lid link always reads open.
        if self.coupling ~= nil and self.coupling.deployAnimObjectSaveId ~= nil and not self.coupling.deployable
        and g_slurryPipeManager ~= nil
        and (self.chain == nil or (#self.chain.segments == 0 and self.chain.liveSegment == nil and self.chain.dockingStation == nil))
        and not g_slurryPipeManager:getCouplingLidOpen(self.coupling) then
            return nil
        end

        if self.chain == nil then
            -- Conduit pump couplings: pipes connect TO them, not FROM them
            if self.coupling ~= nil and g_slurryPipeManager ~= nil then
                local v, _ = g_slurryPipeManager:_findCouplingOwner(self.coupling)
                if v ~= nil and g_slurryPipeManager:isVehicleConduit(v) then return nil end
            end
            if self.coupling.deployable and self.coupling.isDeployed then
                -- [SPS 1.0.0.9.29] Lid-linked coupler: while the linked
                -- AnimatedObject lid is still travelling, offer nothing —
                -- retract/lay/connect only become available once the lid is
                -- fully open. Couplers without a lid link are unaffected
                -- (getCouplingLidOpen returns true for them).
                if g_slurryPipeManager ~= nil and not g_slurryPipeManager:getCouplingLidOpen(self.coupling) then
                    return nil
                end
                return "deployedCoupling"
            end
            
            -- Vehicle couplings: only suppress "lay first pipe" when the player is
            -- actually positioned to connect to a real overlapping coupler (arc-based),
            -- not by a blanket distance radius. Matches the connect/anchor gate used
            -- in getIsActivatable.
            if self.coupling ~= nil and self.coupling.placeable == nil and g_slurryPipeManager ~= nil then
                if g_slurryPipeManager:findOverlappingCoupler(self.coupling) ~= nil then
                    return nil  -- Block: a connectable coupler overlaps — offer connect instead
                end
            end
            
            return "layFirstPipe"
        end
        -- Live pipe being walked: offer finalise (short) or cancel (long press)
        if self.chain.liveSegment ~= nil then
            return "finalisePipe"
        end
        -- No live pipe, no segments, no DS
        if #self.chain.segments == 0 and self.chain.dockingStation == nil then
            -- Vehicle couplings: only suppress "lay first pipe" when the player is
            -- actually positioned to connect to a real overlapping coupler (arc-based),
            -- not by a blanket distance radius. Matches the connect/anchor gate used
            -- in getIsActivatable.
            if self.coupling ~= nil and self.coupling.placeable == nil and g_slurryPipeManager ~= nil then
                if g_slurryPipeManager:findOverlappingCoupler(self.coupling) ~= nil then
                    return nil  -- Block: a connectable coupler overlaps — offer connect instead
                end
            end
            
            return "layFirstPipe"
        end
        -- Segments exist and no live pipe: remove is at the chain start, not here
        if #self.chain.segments > 0 and self.chain.liveSegment == nil then
            -- For vehicle couplings, chain starts 3.5m away — remove is at the chain not here
            if g_slurryPipeManager ~= nil and self.coupling ~= nil then
                local vehicle, _ = g_slurryPipeManager:_findCouplingOwner(self.coupling)
                if vehicle ~= nil then return nil end
            end
            -- Placeable anchor: if the chain's far end is connected to a tanker via a
            -- manual valve, expose valve toggle here too so the player can open/close
            -- the valve from either end of the chain.
            local lastSeg = self.chain.segments[#self.chain.segments]
            if lastSeg ~= nil and lastSeg.chainCoupling ~= nil and lastSeg.chainCoupling.isConnected then
                local cc = lastSeg.chainCoupling
                local partner = cc.connectedPartnerCoupling
                local exposeValve = true
                if partner ~= nil then
                    if partner.valveType == SPS_VALVE_TYPE_HYDRAULIC then exposeValve = false end
                    -- [SPS 1.0.0.9.30] Valve-less partner (valveType="NONE", e.g. a
                    -- store coupler on the baseTank or the separator): the chain
                    -- valve toggle is a remote control for the PARTNER's valve —
                    -- with no valve there, there is nothing to open. Fall through
                    -- to "removePipeChain" exactly as the hydraulic case does.
                    if partner.valveType == SPS_VALVE_TYPE_NONE then exposeValve = false end
                    if g_slurryPipeManager ~= nil then
                        local v, _ = g_slurryPipeManager:_findCouplingOwner(partner)
                        if v ~= nil and g_slurryPipeManager:isVehicleConduit(v) then exposeValve = false end
                    end
                end
                if exposeValve then
                    return cc.valveOpen and "connectedValveOpen" or "connectedValveClosed"
                end
            end
            return "removePipeChain"
        end
        -- DS without segments
        if self.chain.dockingStation ~= nil then
            return (self.chain.anchorCoupling ~= nil and self.chain.anchorCoupling.valveOpen)
                and "dockingStationOpen" or "dockingStationClosed"
        end
        return nil
    end

    -- Terminus (arcIndex > 0) — only locked segments have activatables
    if self.chain == nil then return nil end

    -- End activatable (detNode01 = end of pipe): lay more pipe, docking station, valve control
    if self.isEndActivatable then
        -- Only active when this is the last locked segment
        if self.chain.segments[self.arcIndex + 1] ~= nil then return nil end
        -- Live pipe being walked: normally the anchor activatable offers finalise.
        -- On a free-standing chain (anchorCoupling freed) there is no anchor
        -- activatable, so the last segment's end activatable provides finalise
        -- (short press) / cancel (long press) instead.
        if self.chain.liveSegment ~= nil then
            if self.chain.anchorCoupling == nil then
                return "finalisePipe"
            end
            return nil
        end
        local seg = self.chain.segments[self.arcIndex]
        if seg == nil then return nil end
        if seg.chainCoupling ~= nil and seg.chainCoupling.isConnected then
            -- If connected partner has a cab-controlled valve, no valve prompts here
            local cc = seg.chainCoupling
            if cc.connectedPartnerCoupling ~= nil then
                local partner = cc.connectedPartnerCoupling
                if partner.valveType == SPS_VALVE_TYPE_HYDRAULIC then
                    return "connectedHydraulicValve"
                end
                -- [SPS 1.0.0.9.30] Valve-less partner (valveType="NONE"): nothing
                -- to open on the far side, so this end offers disconnect only —
                -- the exact state a hydraulic partner produces.
                if partner.valveType == SPS_VALVE_TYPE_NONE then
                    return "connectedHydraulicValve"
                end
                if g_slurryPipeManager ~= nil then
                    local v, _ = g_slurryPipeManager:_findCouplingOwner(partner)
                    if v ~= nil and g_slurryPipeManager:isVehicleConduit(v) then
                        return "connectedHydraulicValve"
                    end
                end
            end
            return seg.chainCoupling.valveOpen and "connectedValveOpen" or "connectedValveClosed"
        end
        if self.chain.dockingStation ~= nil then
            return (self.chain.anchorCoupling ~= nil and self.chain.anchorCoupling.valveOpen)
                and "dockingStationOpen" or "dockingStationClosed"
        end
        -- Conduit vehicle anchor: cannot lay more pipe from it
        if g_slurryPipeManager ~= nil and self.chain ~= nil and self.chain.anchorCoupling ~= nil then
            local v, _ = g_slurryPipeManager:_findCouplingOwner(self.chain.anchorCoupling)
            if v ~= nil and g_slurryPipeManager:isVehicleConduit(v) then return nil end
        end
        return "layMorePipe"
    end

    -- Primary activatable (pipeRoot = start of pipe): remove from here
    -- Suppressed for placeable-anchored chains (anchor activatable handles that position).
    -- For vehicle-anchored chains, chain starts 3.5m away so pipeRoot IS the right place.
    -- Use chain.localStart (set at lock time, never reset) rather than anchorCoupling,
    -- so this still works after applyDisconnect has freed chain.anchorCoupling on drive-off.
    if self.arcIndex == 1 then
        -- Suppress the pipeRoot remove only when an anchor activatable exists to handle
        -- removal at that position (placeable-anchored chains, localStart=true + anchor
        -- present). A free-standing chain has anchorCoupling==nil and therefore NO anchor
        -- activatable — this is exactly the state of any chain restored from a savegame
        -- (localStart=true, anchor not re-linked). In that case the pipeRoot MUST offer
        -- removal, otherwise the final chainStart segment can never be removed and it
        -- re-broadcasts as a residual segment to every peer (host/guest desync on restart).
        if self.chain == nil or (self.chain.localStart == true and self.chain.anchorCoupling ~= nil) then
            return nil
        end
    end
    -- Don't show while a live pipe is being walked
    if self.chain.liveSegment ~= nil then return nil end
    return "removePipeChain"
end

function SPSChainActivatable:_getNode()
    if self.arcIndex == 0 then
        -- While live pipe is being walked, follow its end so player can press R
        if self.chain ~= nil and self.chain.liveSegment ~= nil then
            return self.chain.liveSegment.endConnectors
        end
        return self.coupling ~= nil and self.coupling.mountNode or nil
    else
        if self.chain == nil then return nil end
        local seg = self.chain.segments[self.arcIndex]
        if seg == nil then return nil end
        if self.isEndActivatable then
            -- Free-standing finalise: follow the live pipe end so the prompt
            -- stays near the player (no anchor activatable does this for us).
            if self.chain.anchorCoupling == nil and self.chain.liveSegment ~= nil
            and self.chain.segments[self.arcIndex + 1] == nil then
                return self.chain.liveSegment.endConnectors or seg.endConnectors or nil
            end
            return seg.endConnectors or nil   -- end of pipe: lay more / docking station
        else
            return seg.pipeRoot or nil        -- start of pipe: remove from here
        end
    end
end

function SPSChainActivatable:_buildActivateText()
    local state = self:_getState()
    if state == "deployCoupling"          then return g_i18n:getText("action_spsDeployCoupling") end
    if state == "removeCoupling"          then return g_i18n:getText("action_spsRemoveCoupling") end
    if state == "deployedCoupling"        then return g_i18n:getText("action_spsRemoveCoupling") end
    if state == "layFirstPipe"            then return g_i18n:getText("action_spsLayFirstPipe") end
    if state == "finalisePipe"         then return g_i18n:getText("action_spsFinalisePipe") end
    if state == "layMorePipe"          then return g_i18n:getText("action_spsLayPipe") end
    if state == "removePipeChain"      then return g_i18n:getText("action_spsRemovePipe") end
    if state == "dockingStationClosed" then return g_i18n:getText("action_spsRemoveDockingStation") end
    if state == "dockingStationOpen"   then return g_i18n:getText("action_spsRemoveDockingStation") end
    if state == "connectedValveClosed"     then return g_i18n:getText("action_spsDisconnectOrOpenValve") end
    if state == "connectedValveOpen"       then return g_i18n:getText("action_spsCloseValve") end
    if state == "connectedHydraulicValve"  then return g_i18n:getText("action_spsDisconnectPipe") end
    return ""
end