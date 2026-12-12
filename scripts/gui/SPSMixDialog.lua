-- FS25_SlurryPipeSystem
-- Author: Oscar Mods

-- SPSMixDialog.lua
-- [SPS 2026-12-12] Sprayer MIX CALCULATOR (William): at the sprayer's control the player opens a popup that knows the tank
-- size, what is in the tank and the ratio set in the SPS settings, and works out the litres of chemical and of water for
-- the amount of spray wanted. Change any of Spray / Chemical / Water and the other two follow the ratio; the ratio can
-- be changed for this load (it starts on the game's). "Set up sprayer" sets the sprayer to take exactly what is still
-- missing: a chemical dose (SPSM_FillTarget coupler id 255) and a water dose (id 254). Any order of filling.
-- GUI: gui/SPSMixDialog.xml, built from the base game's dialog profiles; DialogElement as TransferMoneyDialog.lua does.
-- Engine facts: Gui:loadGui(xml, name, controller) Gui.lua:165, Gui:showDialog(name) :323; MultiTextOptionElement
-- setTexts / setState(state, forceEvent) / getState, onClick callback (state, element).

SPSMixDialog = {}
local SPSMixDialog_mt = Class(SPSMixDialog, DialogElement)

local MOD_DIR  = g_currentModDirectory
local GUI_NAME = "SPSMixDialog"
local instance = nil   -- a file local on purpose: a class-table field would be inherited from the base class

local function tx(key, fallback)
    if g_i18n ~= nil and g_i18n:hasText(key) then return g_i18n:getText(key) end
    return fallback
end

function SPSMixDialog.new(target, custom_mt)
    local self = DialogElement.new(target, custom_mt or SPSMixDialog_mt)
    self.vehicle = nil
    return self
end

function SPSMixDialog.register()
    if instance ~= nil then return true end
    local dialog = SPSMixDialog.new()
    local ok, err = pcall(function() g_gui:loadGui(MOD_DIR .. "gui/SPSMixDialog.xml", GUI_NAME, dialog) end)
    if not ok or g_gui.guis == nil or g_gui.guis[GUI_NAME] == nil then
        print("[SPS] WARNING: mix calculator popup could not be loaded: " .. tostring(err))
        return false
    end
    instance = dialog
    return true
end

-- open for a sprayer (any machine)
function SPSMixDialog.show(vehicle)
    if vehicle == nil or SPSChemMix == nil or g_gui == nil then return end
    if not SPSMixDialog.register() then return end
    instance.vehicle = vehicle
    g_gui:showDialog(GUI_NAME)
end

-- ---------------------------------------------------------------------------
-- the tank
-- ---------------------------------------------------------------------------
function SPSMixDialog:readTank()
    local v = self.vehicle
    local fui = SPSChemMix.getChemFillUnit(v) or 1
    self.fui   = fui
    self.cap   = v:getFillUnitCapacity(fui) or 0
    self.level = v:getFillUnitFillLevel(fui) or 0
    local st = SPSChemMix.getState(v, fui)
    self.chemL, self.waterL = 0, 0
    if st ~= nil then self.chemL, self.waterL = st.chemL or 0, st.waterL or 0 end
    -- books and tank disagree (ready mix bought before Chem Mixing was on, plain water): what is not booked is water
    if self.chemL + self.waterL < self.level - 0.5 then self.waterL = self.level - self.chemL end
    self.typeTitle = nil
    if st ~= nil and st.type ~= nil then
        local d = g_fillTypeManager:getFillTypeByIndex(st.type)
        self.typeTitle = d ~= nil and d.title or nil
    end
end

function SPSMixDialog:ratio() return SPSChemMix.RATIOS[self.ratioIndex] or SPSChemMix.DEFAULT_RATIO end

-- ---------------------------------------------------------------------------
-- open / lists
-- ---------------------------------------------------------------------------
function SPSMixDialog:onOpen()
    SPSMixDialog:superClass().onOpen(self)
    if self.vehicle == nil then return end
    self:readTank()
    self.ratioIndex = 1
    local n = SPSChemMix.waterParts()
    local texts = {}
    for i, r in ipairs(SPSChemMix.RATIOS) do
        if r == n then self.ratioIndex = i end
        texts[i] = string.format(tx("sps_mixRatio", "Ratio  1 : %d"), r) .. (r == n and tx("sps_mixRatioGame", "  (game setting)") or "")
    end
    self.ratioOption:setTexts(texts)
    self.ratioOption:setState(self.ratioIndex)
    self.titleText:setText(tx("sps_mixTitle", "Mix calculator"))
    self.total = self.cap      -- starts on a full tank
    self:buildLists()
    self:refresh()
end

function SPSMixDialog:onClose()
    SPSMixDialog:superClass().onClose(self)
end

local function steps(from, to, step)
    local t = {}
    local v = from
    while v < to - 0.001 do t[#t + 1] = v; v = v + step end
    t[#t + 1] = to
    return t
end

-- the three selectors' values for this tank and ratio
function SPSMixDialog:buildLists()
    local n, cap = self:ratio(), self.cap
    local minTotal = math.max(50, math.ceil(self.level / 50) * 50)
    if minTotal > cap then minTotal = cap end
    self.sprayValues = steps(minTotal, cap, 50)
    self.chemValues  = steps(0, math.floor(cap / (n + 1) + 0.0001), 1)
    self.waterValues = steps(0, math.floor(cap * n / (n + 1) + 0.0001), 10)
    local function texts(values, fmt)
        local t = {}
        for i, v in ipairs(values) do t[i] = string.format(fmt, v) end
        return t
    end
    self.sprayOption:setTexts(texts(self.sprayValues, tx("sps_mixSpray", "Spray  %d l")))
    self.chemOption:setTexts(texts(self.chemValues,   tx("sps_mixChem",  "Chemical  %d l")))
    self.waterOption:setTexts(texts(self.waterValues, tx("sps_mixWater", "Water  %d l")))
end

local function nearest(values, x)
    local best, bd = 1, math.huge
    for i, v in ipairs(values) do
        local d = math.abs(v - x)
        if d < bd then best, bd = i, d end
    end
    return best
end

-- total -> the three selectors + the text
function SPSMixDialog:refresh(skip)
    local n = self:ratio()
    self.total = math.max(0, math.min(self.cap, self.total))
    local chem  = self.total / (n + 1)
    local water = self.total - chem
    if skip ~= "spray" then self.sprayOption:setState(nearest(self.sprayValues, self.total)) end
    if skip ~= "chem"  then self.chemOption:setState(nearest(self.chemValues, chem)) end
    if skip ~= "water" then self.waterOption:setState(nearest(self.waterValues, water)) end

    self.addChem  = math.max(0, chem - self.chemL)
    self.addWater = math.max(0, water - self.waterL)

    local info = string.format(tx("sps_mixInfoTank", "%s  -  tank %d l"), self.vehicle:getName(), math.floor(self.cap + 0.5))
    if self.level > 0.5 then
        info = info .. "\n" .. string.format(tx("sps_mixInfoHolds", "In the tank now: %.0f l chemical + %.0f l water%s"),
            self.chemL, self.waterL, self.typeTitle ~= nil and ("  (" .. self.typeTitle .. ")") or "")
    else
        info = info .. "\n" .. tx("sps_mixInfoEmpty", "The tank is empty")
    end
    self.infoText:setText(info)

    local res = string.format(tx("sps_mixNeeds", "%.0f l of spray = %.1f l chemical + %.1f l water"), self.total, chem, water)
    res = res .. "\n" .. string.format(tx("sps_mixAdd", "Still to add: %.0f l chemical and %.0f l water"),
        math.floor(self.addChem + 0.5), math.floor(self.addWater + 0.5))
    if chem < self.chemL - 0.5 then
        res = res .. "\n" .. tx("sps_mixTooMuchChem", "The tank already holds more chemical than this mix needs")
    elseif water < self.waterL - 0.5 then
        res = res .. "\n" .. tx("sps_mixTooMuchWater", "The tank already holds more water than this mix needs")
    end
    -- how the field judges it: strength against the ratio set in the game
    local gameN = SPSChemMix.waterParts()
    if n ~= gameN and self.total > 0 then
        local strength = (chem / self.total) * (gameN + 1)
        local band = SPSChemMix.getBand ~= nil and SPSChemMix.getBand(strength) or nil
        local bandName = type(band) == "table" and band[2] or nil
        res = res .. "\n" .. string.format(tx("sps_mixStrength", "Strength on the field: %d%%%s"), math.floor(strength * 100 + 0.5),
            bandName ~= nil and ("  (" .. tostring(bandName) .. ")") or "")
    end
    self.resultText:setText(res)
end

-- ---------------------------------------------------------------------------
-- input
-- ---------------------------------------------------------------------------
function SPSMixDialog:onClickRatio(state)
    self.ratioIndex = state
    self:buildLists()
    self:refresh()
end

function SPSMixDialog:onClickSpray(state)
    self.total = self.sprayValues[state] or self.total
    self:refresh("spray")
end

function SPSMixDialog:onClickChem(state)
    self.total = (self.chemValues[state] or 0) * (self:ratio() + 1)
    self:refresh("chem")
end

function SPSMixDialog:onClickWater(state)
    local n = self:ratio()
    self.total = (self.waterValues[state] or 0) * (n + 1) / n
    self:refresh("water")
end

function SPSMixDialog:onClickFull()
    self.total = self.cap
    self:refresh()
end

function SPSMixDialog:onClickOk()
    local m, v = g_slurryPipeManager, self.vehicle
    if m ~= nil and v ~= nil and m.requestFillTarget ~= nil then
        local chem, water = math.floor((self.addChem or 0) + 0.5), math.floor((self.addWater or 0) + 0.5)
        m:requestFillTarget(v, SlurryPipeManager.FILL_TARGET_CHEM, chem)
        m:requestFillTarget(v, SlurryPipeManager.FILL_TARGET_WATER, water)
        if g_currentMission ~= nil then
            g_currentMission:showBlinkingWarning(string.format(tx("sps_mixSet", "Sprayer set: add %d l chemical and %d l water"), chem, water), 5000)
        end
    end
    self:close()
end

function SPSMixDialog:onClickBack()
    self:close()
end
