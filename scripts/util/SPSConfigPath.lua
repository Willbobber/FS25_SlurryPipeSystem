-- ---------------------------------------------------------------------------
-- [SPS 1.0.2.3] SPSConfigPath - the path SPS matches its config list against.
--
-- SPS finds a vehicle's config by the END of vehicle.configFileName
-- (e.g. "data/vehicles/hardi/aeon5200/aeon5200.xml"). A mod that swaps a vehicle's
-- XML for its own copy changes that path, so the vehicle was no longer recognised.
--
-- MoreRealistic (mod name "MoreRealistic", optional "moreRealisticXmlDatabank") does
-- exactly that: StoreManager.loadItem is redirected to its own file, e.g.
--   <mods>/MoreRealistic/data/overriding/vehicles/hardi/aeon5200.xml
-- Its files are <parentFile> overlays of the original, so nodes and fill units are
-- the original's. It keeps the way back itself:
--   RealisticUtils.getOverridedXmlFileName(mrFileName) -> original file name
-- (tables defaultVehicleMrFilenameToGenuineFilename / databankVehicleMrFilenameToGenuineFilename,
--  keys = lower case MR file name). Read from outside, nothing in that mod is touched.
--
-- SPSConfigPath.matchPath(configFileName) returns the lower case, forward-slash path
-- to suffix-match: the original's when the file is such a replacement, else the
-- file's own. Without that mod it is exactly the old `:lower():gsub("\\", "/")`.
-- ---------------------------------------------------------------------------
SPSConfigPath = {}

SPSConfigPath.MR_MOD_NAME = "MoreRealistic"

local cache  = {}
local logged = {}

local function norm(path)
    return (path:lower():gsub("\\", "/"))
end

-- original file name of a replaced vehicle XML, nil when it is not a replacement
local function replacedOriginal(configFileName)
    if g_modIsLoaded == nil or not g_modIsLoaded[SPSConfigPath.MR_MOD_NAME] then return nil end
    local env = _G[SPSConfigPath.MR_MOD_NAME]
    local ru  = env ~= nil and env.RealisticUtils or nil
    if type(ru) ~= "table" then return nil end

    local genuine = nil
    if type(ru.getOverridedXmlFileName) == "function" then
        local ok, res = pcall(ru.getOverridedXmlFileName, configFileName)
        if ok and type(res) == "string" then genuine = res end
    end
    if genuine == nil then
        local key = configFileName:lower()
        for _, name in ipairs({ "databankVehicleMrFilenameToGenuineFilename", "defaultVehicleMrFilenameToGenuineFilename" }) do
            local map = ru[name]
            if type(map) == "table" then
                local res = map[key] or map[norm(configFileName)]
                if type(res) == "string" then genuine = res break end
            end
        end
    end
    if genuine == nil or genuine == "" then return nil end
    return genuine
end

function SPSConfigPath.matchPath(configFileName)
    if configFileName == nil then return "" end
    local hit = cache[configFileName]
    if hit ~= nil then return hit end

    local own     = norm(configFileName)
    local result  = own
    local genuine = replacedOriginal(configFileName)
    if genuine ~= nil then
        result = norm(genuine):gsub("^%$", "")
        if not logged[configFileName] then
            logged[configFileName] = true
            print(string.format("[SPS] %s replaces %s (MoreRealistic) - SPS config matched on the original", tostring(configFileName), tostring(genuine)))
        end
    end
    cache[configFileName] = result
    return result
end
