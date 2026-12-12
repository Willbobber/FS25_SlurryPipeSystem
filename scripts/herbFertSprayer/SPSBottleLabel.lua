-- FS25_SlurryPipeSystem
-- Author: Oscar Mods
--
-- SPSBottleLabel.lua  -  [SPS 2026-12-12] the label of the 5 L chem bottle (vehicles/chemBottle) shows the product inside
--
-- The bottle's i3d carries one house-style label (chemLabel, fixed artwork) and two parts that follow the product:
--     chemLabelIcon   a square in the label's window: its texture becomes the product's own HUD icon
--                     (FillTypeDesc.hudOverlayFilename, FillTypeDesc.lua:72), so EVERY liquid - base game or any mod's -
--                     shows the right picture with no list kept here. No icon file = the bottle's own drop icon.
--     chemLabelBand   the strip along the top: its colour is the product's colour (two set colours for the base
--                     products, every other product gets its own steady colour worked out from its name).
-- A hand tub (SPSM_IBC registerHandTub) that has both nodes is a labelled bottle; any other tub is left alone.
-- Every machine reads the bottle's own synced fill type, so there is nothing to send.
-- Engine calls: setMaterialDiffuseMapFromFile(material, file, true, true, false) returns the material to put on the node
-- (FillUnit.lua:1904, AdsSystem.lua:115); colorScale is a vehicleShader parameter (vehicleShader.xml:9).

if SPSDebugConfig ~= nil then SPSDebugConfig.log("Build", "[SPS BUILD] SPSBottleLabel loaded") end

SPSBottleLabel = {}
SPSBottleLabel.bottles  = {}      -- [vehicle] = { icon, band, iconMat, ft }
SPSBottleLabel.CHECK_MS = 500
SPSBottleLabel.EMPTY_COLOUR = { 0.25, 0.25, 0.25 }
SPSBottleLabel.COLOURS = {        -- colorScale values (linear)
    HERBICIDE        = { 0.45, 0.03, 0.02 },
    LIQUIDFERTILIZER = { 0.02, 0.22, 0.06 },
}

local function blog(fmt, ...)
    if SPSDebugConfig == nil or not SPSDebugConfig.isOn("SPSBottleLabel") then return end
    print("[SPS BOTTLE] " .. string.format(fmt, ...))
end

-- the product a concentrate stands for ("HERBICIDE_CONC" -> "HERBICIDE")
local function baseName(name)
    if string.sub(name, -5) == "_CONC" then return string.sub(name, 1, -6) end
    return name
end

-- a steady colour for any product name: hue from the name, fixed strength
local function colourOf(name)
    name = baseName(name)
    local set = SPSBottleLabel.COLOURS[name]
    if set ~= nil then return set[1], set[2], set[3] end
    local h = 0
    for i = 1, #name do h = (h * 31 + string.byte(name, i)) % 360 end
    local c, hp = 0.42, h / 60
    local x = c * (1 - math.abs(hp % 2 - 1))
    local r, g, b
    if     hp < 1 then r, g, b = c, x, 0
    elseif hp < 2 then r, g, b = x, c, 0
    elseif hp < 3 then r, g, b = 0, c, x
    elseif hp < 4 then r, g, b = 0, x, c
    elseif hp < 5 then r, g, b = x, 0, c
    else               r, g, b = c, 0, x end
    return r + 0.03, g + 0.03, b + 0.03
end

-- every sprayer liquid (and its concentrate) goes into the bottle: the XML only names the two base products
local function acceptAllLiquids(vehicle)
    local spec = vehicle.spec_fillUnit
    local unit = spec ~= nil and spec.fillUnits ~= nil and spec.fillUnits[1] or nil
    local fm = g_fillTypeManager
    if unit == nil or unit.supportedFillTypes == nil or fm == nil or SPSChemMix == nil or SPSChemMix.collectSprayerLiquids == nil then return 0 end
    local n = 0
    for ft, _ in pairs(SPSChemMix.collectSprayerLiquids(fm)) do
        local d = fm:getFillTypeByIndex(ft)
        local twin = d ~= nil and d.name ~= nil and fm:getFillTypeIndexByName(d.name .. "_CONC") or nil
        for _, idx in ipairs({ ft, twin }) do
            if idx ~= nil and not unit.supportedFillTypes[idx] then
                unit.supportedFillTypes[idx] = true
                n = n + 1
            end
        end
    end
    return n
end

-- called for every hand tub (SlurryPipeManager:registerHandTub), on every machine
function SPSBottleLabel.attach(vehicle)
    if vehicle == nil or SPSBottleLabel.bottles[vehicle] ~= nil or SlurryNodeUtil == nil then return end
    local icon = SlurryNodeUtil.findVehicleNodeByName(vehicle, "chemLabelIcon", false)
    local band = SlurryNodeUtil.findVehicleNodeByName(vehicle, "chemLabelBand", false)
    if icon == nil or band == nil then return end
    local added = acceptAllLiquids(vehicle)
    SPSBottleLabel.bottles[vehicle] = { icon = icon, band = band, iconMat = getMaterial(icon, 0), ft = -1 }
    blog("%s: labelled bottle, %d more liquids accepted", tostring(vehicle.configFileName), added)
    SPSBottleLabel.refresh(vehicle)
end

function SPSBottleLabel.detach(vehicle)
    SPSBottleLabel.bottles[vehicle] = nil
end

function SPSBottleLabel.refresh(vehicle)
    local b = SPSBottleLabel.bottles[vehicle]
    if b == nil or not entityExists(b.icon) or not entityExists(b.band) then return end
    local ft = FillType.UNKNOWN
    if vehicle.getFillUnitFillLevel ~= nil and (vehicle:getFillUnitFillLevel(1) or 0) > 0 then
        ft = vehicle:getFillUnitFillType(1) or FillType.UNKNOWN
    elseif vehicle.propertyState == VehiclePropertyState.SHOP_CONFIG then
        -- the shop preview holds nothing: show what this configuration is sold with (FillUnit.lua:337)
        local unit = vehicle.spec_fillUnit ~= nil and vehicle.spec_fillUnit.fillUnits ~= nil and vehicle.spec_fillUnit.fillUnits[1] or nil
        if unit ~= nil and (unit.startFillLevel or 0) > 0 then ft = unit.startFillTypeIndex or FillType.UNKNOWN end
    end
    if ft == b.ft then return end
    b.ft = ft
    local desc = ft ~= FillType.UNKNOWN and g_fillTypeManager:getFillTypeByIndex(ft) or nil
    if desc == nil or desc.name == nil then
        setVisibility(b.icon, false)
        local e = SPSBottleLabel.EMPTY_COLOUR
        setShaderParameter(b.band, "colorScale", e[1], e[2], e[3], 0, false)
        blog("%s: empty label", tostring(vehicle.configFileName))
        return
    end
    local file = desc.hudOverlayFilename
    if file ~= nil and file ~= "" and fileExists(file) then
        setMaterial(b.icon, setMaterialDiffuseMapFromFile(b.iconMat, file, true, true, false), 0)
    else
        setMaterial(b.icon, b.iconMat, 0)       -- the bottle's own drop icon
    end
    setVisibility(b.icon, true)
    local r, g, bl = colourOf(desc.name)
    setShaderParameter(b.band, "colorScale", r, g, bl, 0, false)
    blog("%s: label -> %s (icon %s)", tostring(vehicle.configFileName), desc.name, tostring(file))
end

-- every frame from SlurryPipeManager:update; the bottles are looked at twice a second
function SPSBottleLabel.update(dt)
    SPSBottleLabel._t = (SPSBottleLabel._t or 0) + dt
    if SPSBottleLabel._t < SPSBottleLabel.CHECK_MS then return end
    SPSBottleLabel._t = 0
    for vehicle, _ in pairs(SPSBottleLabel.bottles) do
        if vehicle.isDeleted or vehicle.rootNode == nil then
            SPSBottleLabel.bottles[vehicle] = nil
        else
            SPSBottleLabel.refresh(vehicle)
        end
    end
end
