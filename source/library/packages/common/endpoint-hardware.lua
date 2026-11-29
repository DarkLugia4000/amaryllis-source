-- Section: Shared endpoint hardware | Configuration, remote routing and transmission operations.
-- Configuration loading is shared without constructing lift control on thrust-only nodes.
local Endpoint = {}
local basePeripheralApi = peripheral
-- Parse a remote peripheral name into its modem side and remote name.
local function splitRemote(name)
    if type(name) ~= "string" then return nil end
    local side, remoteName = name:match("^@remote:([^:]+):(.+)$")
    if side and remoteName then return side, remoteName end
end
-- Section: Endpoint context | Configuration, discovery and command identity.
-- Summary: Construct the configured remote-peripheral facade and its method routing.
local function makeRemotePeripheralApi(base, remoteSides, includeLocal)
    base=base or basePeripheralApi
    local sides,modems={},{}
    for _,side in ipairs(remoteSides or {}) do if type(side)=="string" and side:match("^[a-z]+$") then sides[#sides+1]=side end end
    table.sort(sides)
    local function modemFor(side)
        if modems[side] then return modems[side] end
        local ok,obj=pcall(base.wrap,side)
        if ok and type(obj)=="table" and type(obj.getNamesRemote)=="function" then modems[side]=obj;return obj end
    end
    local function remoteNames(side)
        local modem=modemFor(side);if not modem then return {} end
        local ok,names=pcall(modem.getNamesRemote);if not ok or type(names)~="table" then return {} end;return names
    end
    local function route(name)
        local side,remoteName=splitRemote(name);if side and remoteName then return modemFor(side),remoteName,side end
    end
    local function containsType(value,expected)
        if type(value)=="string" then return value==expected end
        if type(value)=="table" then
            for _,kind in ipairs(value) do if kind==expected then return true end end
        end
        return false
    end
    local function returnedTypeMatches(expected,...)
        for i=1,select("#",...) do
            if containsType(select(i,...),expected) then return true end
        end
        return false
    end
    local api={}
    -- Summary: Return the peripheral names exposed by the configured facade.
    function api.getNames()
        local result,seen={},{}
        if includeLocal ~= false then
            local ok,names=pcall(base.getNames);if not ok or type(names)~="table" then return nil,names end
            for _,name in ipairs(names) do if type(name)=="string" and not seen[name] then result[#result+1]=name;seen[name]=true end end
        end
        for _,side in ipairs(sides) do for _,name in ipairs(remoteNames(side)) do if type(name)=="string" then local key="@remote:"..side..":"..name;if not seen[key] then result[#result+1]=key;seen[key]=true end end end end
        table.sort(result);return result
    end
    function api.getRouteSide(name) local _,_,side=route(name);if side then return side end;for _,candidate in ipairs(sides) do if name==candidate then return candidate end end end
    function api.getType(name) local modem,remoteName=route(name);if modem then return modem.getTypeRemote(remoteName) end;return base.getType(name) end
    -- Summary: Check the exposed peripheral's reported type.
    function api.hasType(name,expected)
        local modem,remoteName=route(name)
        if modem then
            if type(modem.hasTypeRemote)=="function" then
                return modem.hasTypeRemote(remoteName,expected)
            end
            return returnedTypeMatches(expected,modem.getTypeRemote(remoteName))
        end
        if type(base.hasType)=="function" then return base.hasType(name,expected) end
        return returnedTypeMatches(expected,base.getType(name))
    end
    function api.getMethods(name) local modem,remoteName=route(name);if modem then return modem.getMethodsRemote(remoteName) end;return base.getMethods(name) end
    function api.call(name,method,...) local modem,remoteName=route(name);if modem then return modem.callRemote(remoteName,method,...) end;return base.call(name,method,...) end
    function api.wrap(name)
        local modem,remoteName=route(name);if not modem then return base.wrap(name) end
        local ok,methods=pcall(modem.getMethodsRemote,remoteName);if not ok or type(methods)~="table" then return nil end
        local object={};for _,method in ipairs(methods) do if type(method)=="string" then object[method]=function(...) return modem.callRemote(remoteName,method,...) end end end;return object
    end
    return api
end
-- Summary: Build getter/setter bindings for the supported lift hardware interface.
local function readJSON(path)
    if not fs or type(fs.open) ~= "function" then
        return nil, "ComputerCraft filesystem API is unavailable"
    end
    local handle, openError = fs.open(path, "r")
    if not handle then return nil, "cannot open " .. path .. ": " .. tostring(openError) end
    local raw = handle.readAll()
    handle.close()
    if type(raw) ~= "string" then return nil, "configuration file is empty" end

    local decode = textutils and (textutils.unserializeJSON or textutils.unserialiseJSON or textutils.parseJSON)
    if type(decode) ~= "function" then return nil, "JSON decoder is unavailable" end
    local ok, config = pcall(decode, raw)
    if not ok or type(config) ~= "table" then
        return nil, "configuration JSON could not be decoded: " .. tostring(config)
    end
    return config
end

local HARDWARE_PATH = "/avionics/data/chamber-hardware.json"
local hardwareFields={"providerDiscovery","activationFrequency","trimActivationFrequency","altitudeSensor",
    "networks","bindings","primaryDirection","peripherals"}
-- Deep-copy decoded configuration data so hardware settings retain separate ownership.
local function copy(value)
    if type(value)~="table" then return value end
    local out={};for k,v in pairs(value) do out[k]=copy(v) end;return out
end
-- Section: Endpoint context | Configuration, discovery and command identity.
-- Summary: Serialize and save the selected JSON record.
local function saveJSON(path,value)
    local encode=textutils and (textutils.serializeJSON or textutils.serialiseJSON)
    if not encode then return false,"JSON encoder unavailable" end
    local ok,issue=pcall(function()
        fs.makeDir("/avionics/data")
        local h=assert(fs.open(path..".new","w"));h.write(encode(value));h.close()
        local verified=assert(readJSON(path..".new"))
        if fs.exists(path..".bak") then fs.delete(path..".bak") end
        if fs.exists(path) then fs.move(path,path..".bak") end
        fs.move(path..".new",path)
    end)
    if not ok then pcall(function()
        if not fs.exists(path) and fs.exists(path..".bak") then fs.move(path..".bak",path) end
    end) end
    return ok,issue
end
-- Summary: Read the lift/thrust role configuration and validate its structure.
local function loadConfig(path)
    local config,issue=readJSON(path);if not config then return nil,issue end
    config,issue=require("avionics.app_identity").normalize(config)
    if not config then return nil,issue end
    -- Installation identity stays in config.json. User hardware survives package updates.
    if not config.providerDiscovery then return config end
    if not fs.exists(HARDWARE_PATH) and (fs.exists(HARDWARE_PATH..".bak") or fs.exists(HARDWARE_PATH..".new")) then
        return nil,"CHAMBER_HARDWARE_SAVE_INTERRUPTED: restore chamber-hardware.json from .bak or .new"
    end
    local settings
    if fs.exists(HARDWARE_PATH) then
        settings,issue=readJSON(HARDWARE_PATH)
        if not settings then return nil,"CHAMBER_HARDWARE_JSON: "..tostring(issue) end
    else
        settings={schemaVersion=1,role=config.role,peripherals={steamVents={},trimBurner="",activationBridge="",altitudeSensor=""}}
        for _,key in ipairs(hardwareFields) do if config[key]~=nil then settings[key]=copy(config[key]) end end
        local saved,why=saveJSON(HARDWARE_PATH,settings)
        if not saved then return nil,"CHAMBER_HARDWARE_SAVE_FAILED: "..tostring(why) end
    end
    if settings.schemaVersion~=1 or settings.role~=config.role then return nil,"CHAMBER_HARDWARE_IDENTITY_MISMATCH" end
    for _,key in ipairs(hardwareFields) do if settings[key]~=nil then config[key]=copy(settings[key]) end end
    config.hardwareSettingsPath=HARDWARE_PATH
    return config
end
local function buildThrustAdapter()-- Read-only discovery and the sole transmission writer for thrust controllers.
-- This adapter uses only APIs checked in the installed Create Propulsion jar
-- and the existing Amaryllis propulsion reference. It never infers RPM or force
-- from a transmission shift-level readback.
local Hardware = {}

local defaultPeripheralApi = peripheral
local configuredPeripheralApi
local TRANSMISSION_TYPE = "redstone_transmission"
local BEARING_TYPE = "propeller_bearing"
local BRIDGE_TYPE = "redstone_link_bridge"
local MAX_SHIFT_LEVEL = 256 -- installed 1.1.5 source: ratio = shift_level / 256
local RAW_VALUE_LIMIT = 1000000000000 -- wire-format bound only; no measurement units are inferred

-- Check whether the supplied value is a finite Lua number.
local function finite(value)
    return type(value) == "number" and value == value and
        value ~= math.huge and value ~= -math.huge
end

-- Check whether the supplied value is a finite whole number.
local function integer(value)
    return finite(value) and value % 1 == 0
end

-- Summary: Return discovered names in deterministic order.
local function sortedNames(api)
    local ok, names = pcall(api.getNames)
    if not ok or type(names) ~= "table" then
        return nil, "could not list peripherals: " .. tostring(names)
    end
    table.sort(names)
    return names
end

-- Summary: Check the reported peripheral type against the requested interface.
local function hasType(api, name, expected)
    if type(api.hasType) == "function" then
        local ok, result = pcall(api.hasType, name, expected)
        if ok and result == true then return true end
    end
    if type(api.getType) == "function" then
        local values = { pcall(api.getType, name) }
        if values[1] then
            for index = 2, #values do
                if values[index] == expected then return true end
            end
        end
    end
    return false
end

-- Wrap the selected peripheral; returns nil if wrapping fails or returns an invalid object.
local function wrap(api, name)
    local ok, object = pcall(api.wrap, name)
    if not ok or type(object) ~= "table" then return nil end
    return object
end

-- Call a peripheral method under pcall and return its value or failure reason.
local function invoke(object, method, ...)
    local fn = object and object[method]
    if type(fn) ~= "function" then return false, "missing " .. method end
    local result = { pcall(fn, ...) }
    if not result[1] then return false, tostring(result[2]) end
    return true, result[2]
end

-- Read and validate an optional method; returns the value and a validity flag.
local function readOptional(object, method, valid)
    if type(object and object[method]) ~= "function" then return nil, false end
    local ok, value = invoke(object, method)
    if not ok or not valid(value) then return nil, false end
    return value, true
end

-- Validate three finite vector components within the wire-format magnitude bound.
local function validVector(value)
    if type(value) ~= "table" then return false end
    local x, y, z = value.x or value[1], value.y or value[2], value.z or value[3]
    return finite(x) and finite(y) and finite(z) and math.abs(x) <= RAW_VALUE_LIMIT and
        math.abs(y) <= RAW_VALUE_LIMIT and math.abs(z) <= RAW_VALUE_LIMIT
end

function Hardware.isInteger(value)
    return integer(value)
end

-- Summary: Set the peripheral facade used for chamber hardware discovery and calls.
function Hardware.setPeripheralApi(api) configuredPeripheralApi=api end
-- Summary: Construct the role's configured local/remote peripheral access.
function Hardware.remotePeripheral(config)
    local sides,seen={},{}
    local function add(side) if type(side)=="string" and not seen[side] then sides[#sides+1]=side;seen[side]=true end end
    for _,side in pairs(config and config.networks or {}) do add(side) end
    for _,binding in pairs(config and config.bindings or {}) do add(binding.networkSide) end
    if config and config.primaryDirection and config.primaryDirection.link then add(config.primaryDirection.link.side) end
    add("top")
    return makeRemotePeripheralApi(defaultPeripheralApi,sides)
end

-- Summary: Discover and bind the configured role hardware.
function Hardware.discover(api)
    api = api or configuredPeripheralApi or defaultPeripheralApi
    if type(api) ~= "table" or type(api.getNames) ~= "function" or type(api.wrap) ~= "function" then
        return nil, "ComputerCraft peripheral API is unavailable"
    end
    local names, reason = sortedNames(api)
    if not names then return nil, reason end
    local found = { all = {}, transmissions = {}, bearings = {}, bridges = {} }
    for _, name in ipairs(names) do
        local object = wrap(api, name)
        if object then
            local routeSide = type(api.getRouteSide)=="function" and api.getRouteSide(name) or nil
            local entry = { name = name, object = object, networkSide = routeSide }
            found.all[#found.all + 1] = entry
            if hasType(api, name, TRANSMISSION_TYPE) then
                found.transmissions[#found.transmissions + 1] = entry
            end
            if hasType(api, name, BEARING_TYPE) then
                found.bearings[#found.bearings + 1] = entry
            end
            if hasType(api, name, BRIDGE_TYPE) then
                found.bridges[#found.bridges + 1] = entry
            end
        end
    end
    return found
end

-- Summary: Build the deterministic configured hardware identity used by binding checks.
function Hardware.inventoryFingerprint(role, bindings)
    local rows = { tostring(role or "") }
    local names = {}
    for drive, binding in pairs(bindings or {}) do names[#names + 1] = drive end
    table.sort(names)
    for _, drive in ipairs(names) do
        local binding = bindings[drive] or {}
        rows[#rows + 1] = drive .. "=" .. (binding.networkSide and ("@" .. tostring(binding.networkSide)) or tostring(binding.peripheral or ""))
    end
    return table.concat(rows, "|")
end

-- Sensor role reads only known PropellerBearing getters. Each raw field keeps
-- its getter name and validity flag, so an undocumented unit is never invented.
-- Section: Readbacks | Timestamped physical observations and status.
-- Summary: Read and validate one configured propulsion bearing observation.
function Hardware.readBearing(entry)
    local object = entry and entry.object
    if not object then return nil, "bearing is unavailable" end
    local reading = { name = tostring(entry.name or "unknown"):gsub("[%c]", " "):sub(1, 128), validity = {} }
    local fields = {
        { getter = "getSpeed", field = "speedRaw", valid = function(v) return finite(v) and math.abs(v) <= RAW_VALUE_LIMIT end },
        { getter = "getThrust", field = "thrustRaw", valid = function(v) return finite(v) and math.abs(v) <= RAW_VALUE_LIMIT end },
        { getter = "getThrustVector", field = "thrustVector", valid = validVector },
        { getter = "getThrustHandedness", field = "thrustHandedness", valid = function(v)
            return v == "left_handed" or v == "right_handed"
        end },
        { getter = "isAssembled", field = "assembled", valid = function(v) return type(v) == "boolean" end },
    }
    for _, definition in ipairs(fields) do
        local value, valid = readOptional(object, definition.getter, definition.valid)
        reading.validity[definition.field] = valid
        if valid then reading[definition.field] = value end
    end
    return reading
end

-- Summary: Read the configured propulsion bearing observations.
function Hardware.readBearings(found)
    local readings = {}
    local allThrustAndAxisValid = #((found and found.bearings) or {}) > 0
    local anyUseful = false
    for _, entry in ipairs((found and found.bearings) or {}) do
        if #readings >= 32 then break end -- stay inside the core's bounded packet schema
        local reading = Hardware.readBearing(entry)
        readings[#readings + 1] = reading
        if not reading.validity.thrustRaw or not reading.validity.thrustVector then
            allThrustAndAxisValid = false
        end
        if reading.validity.speedRaw or reading.validity.thrustRaw or reading.validity.thrustVector then
            anyUseful = true
        end
    end
    return readings, allThrustAndAxisValid, anyUseful
end

-- Section: Endpoint context | Configuration, discovery and command identity.
-- Summary: Resolve the configured controller-to-drive hardware bindings.
function Hardware.controllerBindings(config, found)
    local bindings, reasons = {}, {}
    local source = config and config.bindings or {}
    local byName = {}
    for _, entry in ipairs((found and found.transmissions) or {}) do
        byName[entry.name] = entry
    end
    for drive, definition in pairs((config and config.drives) or {}) do
        local binding = source[drive] or {}
        local name = binding.peripheral
        local selected
        if type(binding.networkSide)=="string" then
            local candidates={}
            for _,entry in ipairs((found and found.transmissions) or {}) do
                if entry.networkSide==binding.networkSide then candidates[#candidates+1]=entry end
            end
            if #candidates==1 then selected=candidates[1]
            elseif #candidates>1 then reasons[#reasons+1]="TRANSMISSION_AMBIGUOUS_ON_NETWORK:"..drive end
        elseif type(name)=="string" and name~="" then
            selected=byName[name]
            if not selected and name=="top" then
                local candidates={}
                for _,entry in ipairs((found and found.transmissions) or {}) do if entry.networkSide=="top" then candidates[#candidates+1]=entry end end
                if #candidates==1 then selected=candidates[1] elseif #candidates>1 then reasons[#reasons+1]="TRANSMISSION_AMBIGUOUS_ON_TOP:"..drive end
            end
        end
        if (type(name)~="string" or name=="") and type(binding.networkSide)~="string" then
            reasons[#reasons+1]="UNBOUND_TRANSMISSION:"..drive
        elseif not selected then
            reasons[#reasons+1]="TRANSMISSION_MISSING_OR_WRONG_TYPE:"..drive
        else
            local object=selected.object
            for _,method in ipairs({"getTransmissionMode","setTransmissionMode","getShiftLevel","setShiftLevel"}) do
                if type(object[method])~="function" then reasons[#reasons+1]="TRANSMISSION_METHOD_MISSING:"..drive..":"..method end
            end
            bindings[drive]={name=selected.name,object=object,definition=definition,binding=binding,networkSide=selected.networkSide}
        end
    end
    local used = {}
    for drive, binding in pairs(bindings) do
        if used[binding.name] then reasons[#reasons + 1] = "TRANSMISSION_BOUND_TWICE:" .. drive
        else used[binding.name] = drive end
    end
    return bindings, reasons
end

-- Section: Readbacks | Timestamped physical observations and status.
-- Summary: Read the selected gearshift's current drive level.
function Hardware.readShift(binding, allowed)
    if not binding or not binding.object then return nil, "transmission is not bound" end
    local modeOk, mode = invoke(binding.object, "getTransmissionMode")
    if not modeOk then return nil, "getTransmissionMode failed: " .. tostring(mode) end
    if type(allowed) == "function" and not allowed() then return nil, "command authority expired after reading mode" end
    local levelOk, level = invoke(binding.object, "getShiftLevel")
    if not levelOk then return nil, "getShiftLevel failed: " .. tostring(level) end
    if type(allowed) == "function" and not allowed() then return nil, "command authority expired after reading shift" end
    mode = type(mode) == "string" and mode:lower() or mode
    if mode == "incremental" then
        if not integer(level) or level < 0 or level > MAX_SHIFT_LEVEL then
            return nil, "incremental shift readback is outside 0..256"
        end
    elseif mode == "direct" then
        -- Direct mode reports a 0..15 value. Preserve it as raw readback and
        -- leave controller command readiness false until mode is verified.
        if not integer(level) or level < 0 or level > 15 then
            return nil, "direct shift readback is outside 0..15"
        end
    else
        return nil, "transmission mode readback is invalid"
    end
    return level, nil, mode
end

-- Summary: Read and validate the configured controller drive levels.
function Hardware.readReadbacks(bindings)
    local result = {}
    for drive, binding in pairs(bindings or {}) do
        local level, reason, mode = Hardware.readShift(binding)
        result[drive] = { shiftLevel = level, mode = mode, valid = level ~= nil, reason = reason }
    end
    return result
end

-- Calling setters is deliberately isolated here. The caller must first pass
-- config, session, sole-writer, slew, and opposition checks in main.lua.
-- Section: Output operations | Verified targets applied under current authority.
-- Summary: Calling setters is deliberately isolated here. The caller must first pass config, session, sole-writer, slew, and opposition checks in main.lua.
function Hardware.writeShift(binding, level, allowed)
    if type(allowed) == "function" and not allowed() then return false, "command authority expired" end
    if not integer(level) or level < 0 or level > MAX_SHIFT_LEVEL then
        return false, "shift level must be an integer from 0 through 256"
    end
    local object = binding and binding.object
    if not object then return false, "transmission is not bound" end
    local modeOk, mode = invoke(object, "getTransmissionMode")
    if not modeOk then return false, "getTransmissionMode failed: " .. tostring(mode) end
    if type(allowed) == "function" and not allowed() then return false, "command authority expired after reading mode" end
    mode = type(mode) == "string" and mode:lower() or mode
    if mode ~= "incremental" then return false, "transmission mode must already be incremental" end
    local setOk, setError = invoke(object, "setShiftLevel", level)
    if not setOk then return false, "setShiftLevel failed: " .. tostring(setError) end
    if type(allowed) == "function" and not allowed() then return false, "command authority expired after setting shift level" end
    return true
end

-- Safe zero is allowed after a command lease expires so the controller can
-- ramp down. It still verifies the live mode and shift range on every call.
-- Summary: Safe zero is allowed after a command lease expires so the controller can ramp down. It still verifies the live mode and shift range on every call.
function Hardware.writeSafeZero(binding, allowed)
    local object = binding and binding.object
    if not object then return false, "transmission is not bound" end
    if type(allowed) == "function" and not allowed() then return false, "writer job was superseded" end
    local modeOk, mode = invoke(object, "getTransmissionMode")
    if not modeOk then return false, "getTransmissionMode failed: " .. tostring(mode) end
    if type(allowed) == "function" and not allowed() then return false, "writer job was superseded after reading mode" end
    mode = type(mode) == "string" and mode:lower() or mode
    local levelOk, level = invoke(object, "getShiftLevel")
    if not levelOk then return false, "getShiftLevel failed: " .. tostring(level) end
    if type(allowed) == "function" and not allowed() then return false, "writer job was superseded after reading shift" end
    if mode == "direct" then
        if not integer(level) or level < 0 or level > 15 then return false, "direct shift readback is outside 0..15" end
    elseif mode == "incremental" then
        if not integer(level) or level < 0 or level > MAX_SHIFT_LEVEL then return false, "incremental shift readback is outside 0..256" end
    else
        return false, "transmission mode readback is invalid"
    end
    local zeroOk, zeroError = invoke(object, "setShiftLevel", 0)
    if not zeroOk then return false, "safe zero command failed: " .. tostring(zeroError) end
    if type(allowed) == "function" and not allowed() then return false, "writer job was superseded after safe zero" end
    return true
end

-- One-shot startup commissioning is deliberately separate from the runtime
-- writer. It first validates every transmission, then zeroes every drive and
-- reads all zeros back before changing any mode. The caller runs this before
-- starting network/writer loops, so no command task can race these setters.
-- Summary: Verify configured drive zero and bounded incremental commissioning readbacks.
function Hardware.commissionZeroAndIncremental(bindings, drives, allowed, wait)
    local function stillAllowed()
        return type(allowed) ~= "function" or allowed() == true
    end
    if type(bindings) ~= "table" or type(drives) ~= "table" or #drives == 0 then
        return false, "commissioning has no configured drives"
    end
    local before = {}
    for _, drive in ipairs(drives) do
        if not stillAllowed() then return false, "commissioning authority expired during preflight" end
        local binding = bindings[drive]
        if not binding or not binding.object then return false, "commissioning drive is unbound: " .. tostring(drive) end
        for _, method in ipairs({ "getTransmissionMode", "setTransmissionMode", "getShiftLevel", "setShiftLevel" }) do
            if type(binding.object[method]) ~= "function" then
                return false, "commissioning method missing for " .. tostring(drive) .. ": " .. method
            end
        end
        local level, reason, mode = Hardware.readShift(binding, stillAllowed)
        if level == nil then return false, "commissioning preflight failed for " .. tostring(drive) .. ": " .. tostring(reason) end
        before[drive] = { level = level, mode = mode }
    end

    -- Establish a complete zero baseline before any mode setter is called.
    for _, drive in ipairs(drives) do
        if not stillAllowed() then return false, "commissioning authority expired before zero write" end
        local ok, reason = invoke(bindings[drive].object, "setShiftLevel", 0)
        if not ok then return false, "zero write failed for " .. tostring(drive) .. ": " .. tostring(reason) end
        if not stillAllowed() then return false, "commissioning authority expired after zero write" end
    end
    -- Summary: Verify each configured output against the requested target and current authority.
    local function verifyAll(predicate, description)
        local lastReason
        for attempt = 1, 10 do
            local allVerified = true
            for _, drive in ipairs(drives) do
                if not stillAllowed() then return false, "commissioning authority expired during " .. description end
                local level, reason, mode = Hardware.readShift(bindings[drive], stillAllowed)
                if level == nil or not predicate(level, mode) then
                    allVerified = false
                    lastReason = tostring(reason or ("expected " .. description .. ", got mode=" ..
                        tostring(mode) .. " level=" .. tostring(level) .. " on " .. tostring(drive)))
                end
            end
            if allVerified then return true end
            if attempt < 10 and type(wait) == "function" then
                if not stillAllowed() then return false, "commissioning authority expired before " .. description .. " retry" end
                local ok, reason = pcall(wait, 0.1)
                if not ok then return false, "commissioning wait failed: " .. tostring(reason) end
            end
        end
        return false, description .. " readback timed out: " .. tostring(lastReason)
    end
    local zeroVerified, zeroReason = verifyAll(function(level) return level == 0 end, "zero")
    if not zeroVerified then
        return false, zeroReason
    end

    -- Only after every output reads zero may a direct-mode transmission move
    -- into incremental mode. Already-incremental devices are left untouched.
    for _, drive in ipairs(drives) do
        if before[drive].mode ~= "incremental" then
            if not stillAllowed() then return false, "commissioning authority expired before mode write" end
            local ok, reason = invoke(bindings[drive].object, "setTransmissionMode", "incremental")
            if not ok then return false, "incremental mode write failed for " .. tostring(drive) .. ": " .. tostring(reason) end
            if not stillAllowed() then return false, "commissioning authority expired after mode write" end
        end
    end
    local finalVerified, finalReason = verifyAll(function(level, mode)
        return mode == "incremental" and level == 0
    end, "incremental zero")
    if not finalVerified then
        return false, finalReason
    end
    return true
end

function Hardware.expectedShift(normalized, zeroLevel, fullLevel)
    if not finite(normalized) or normalized < 0 or normalized > 1 then return nil end
    if not integer(zeroLevel) or not integer(fullLevel) or zeroLevel < 0 or fullLevel > MAX_SHIFT_LEVEL or
        fullLevel < zeroLevel then return nil end
    return math.floor(zeroLevel + (fullLevel - zeroLevel) * normalized + 0.5)
end

-- Section: Endpoint context | Configuration, discovery and command identity.
-- Summary: Resolve the configured primary-propeller direction-control link.
function Hardware.primaryDirectionBinding(config, found)
    local definition=config and config.primaryDirection and config.primaryDirection.link
    if type(definition)~="table" or type(definition.side)~="string" then return nil,"DIRECTION_LINK_NOT_CONFIGURED" end
    local matches={}
    for _,entry in ipairs((found and found.bridges) or {}) do if entry.networkSide==definition.side then matches[#matches+1]=entry end end
    if #matches~=1 then return nil,#matches==0 and "DIRECTION_BRIDGE_MISSING" or "DIRECTION_BRIDGE_AMBIGUOUS" end
    local object=matches[1].object
    if type(object.getLinkSignal)~="function" or type(object.sendLinkSignal)~="function" then return nil,"DIRECTION_BRIDGE_METHOD_MISSING" end
    return {object=object,name=matches[1].name,link=definition}
end

function Hardware.readDirectionSignal(binding)
    if not binding or not binding.object then return nil,"DIRECTION_BRIDGE_UNAVAILABLE" end
    local ok,signal=invoke(binding.object,"getLinkSignal",binding.link.itemID1,binding.link.itemID2)
    if not ok or not integer(signal) or (signal~=0 and signal~=15) then return nil,"DIRECTION_SIGNAL_READBACK_INVALID" end
    return signal
end

-- Section: Output operations | Verified targets applied under current authority.
-- Summary: Write the validated direction signal to its configured link.
function Hardware.writeDirectionSignal(binding,signal,allowed,wait)
    if not binding or not binding.object or (signal~=0 and signal~=15) then return false,"DIRECTION_REQUEST_INVALID" end
    if type(allowed)=="function" and not allowed() then return false,"DIRECTION_AUTHORITY_EXPIRED" end
    local sent,reason=invoke(binding.object,"sendLinkSignal",binding.link.itemID1,binding.link.itemID2,signal)
    if not sent then return false,"DIRECTION_LINK_WRITE_FAILED:"..tostring(reason) end
    if type(allowed)=="function" and not allowed() then return false,"DIRECTION_AUTHORITY_EXPIRED_AFTER_WRITE" end
    wait=wait or (os and os.sleep) or rawget(_G,"sleep")
    local readError
    for attempt=1,3 do
        if type(allowed)=="function" and not allowed() then return false,"DIRECTION_AUTHORITY_EXPIRED_AFTER_WRITE" end
        local actual,issue=Hardware.readDirectionSignal(binding)
        readError=issue
        if type(allowed)=="function" and not allowed() then return false,"DIRECTION_AUTHORITY_EXPIRED_AFTER_WRITE" end
        if actual==signal then return true end
        if attempt<3 and type(wait)=="function" then wait(0.05) else break end
    end
    return false,readError or "DIRECTION_SIGNAL_READBACK_MISMATCH"
end
Hardware.constants = {
    transmissionType = TRANSMISSION_TYPE,
    bearingType = BEARING_TYPE,
    bridgeType = BRIDGE_TYPE,
    maxShiftLevel = MAX_SHIFT_LEVEL,
}

return Hardware
end

-- Section: Corner observations | Retained read-only altitude service on thrust computers.
local function finite(value)
    return type(value) == "number" and value == value and
        value ~= math.huge and value ~= -math.huge
end

local function integer(value)
    return finite(value) and value % 1 == 0
end

local function callApi(api, functionName, ...)
    local method = api and api[functionName]
    if type(method) ~= "function" then
        return false, "peripheral." .. functionName .. " is unavailable"
    end
    local packed = { pcall(method, ...) }
    if not packed[1] then return false, tostring(packed[2]) end
    return true, packed[2]
end

local function callPeripheral(api, name, method, ...)
    return callApi(api, "call", name, method, ...)
end

local function methodSet(api, name)
    local ok, methods = callApi(api, "getMethods", name)
    if not ok or type(methods) ~= "table" then return nil, tostring(methods) end
    local set = {}
    for _, method in ipairs(methods) do
        if type(method) == "string" then set[method] = true end
    end
    return set
end

-- Summary: Read and validate the selected numeric or typed observation.
local function value(api, name, method, expectedType)
    local ok, result = callPeripheral(api, name, method)
    if not ok then return nil, false, tostring(result) end
    if expectedType == "number" then
        if not finite(result) then return nil, false, method .. " did not return a finite number" end
    elseif expectedType == "integer" then
        if not integer(result) then return nil, false, method .. " did not return an integer" end
    elseif expectedType == "boolean" then
        if type(result) ~= "boolean" then return nil, false, method .. " did not return true or false" end
    elseif expectedType == "string" then
        if type(result) ~= "string" then return nil, false, method .. " did not return text" end
    end
    return result, true
end

-- Summary: Read the configured corner sensor and return its height, offset and validity.
-- Keeps the existing single-sensor discovery and optional vertical-speed behavior.
function Endpoint.sampleAltitude(config, api, now)
    local result = { valid = false, unit = "world Y", sampledAt = now }
    if config.relayChildRole then
        local a=os.__amaryllisCornerAltitude
        if a and a.valid and finite(a.receivedAt) and now>=a.receivedAt and now-a.receivedAt<=1.5 and
            finite(a.sampleEpochMs) and os.epoch("utc")>=a.sampleEpochMs and os.epoch("utc")-a.sampleEpochMs<=1500 then
            result.valid=true;result.sensorWorldY=a.sensorWorldY;result.lowestPointWorldY=a.sensorWorldY-4
            result.lowestPointOffsetBlocks=4;result.source="thrust:"..tostring(a.source)
        else result.reason="THRUST_ALTITUDE_UNAVAILABLE_OR_STALE" end
        return result
    end
    local definition = config.altitudeSensor
    if type(definition) ~= "table" then
        result.reason = "ALTITUDE_SENSOR_NOT_CONFIGURED"
        return result
    end
    local name = definition.name
    if name == "" then
        local ok, names = callApi(api, "getNames")
        local candidates = {}
        if ok and type(names) == "table" then
            for _, candidate in ipairs(names) do
                local typeOk, matches = callApi(api, "hasType", candidate, "altitude_sensor")
                if typeOk and matches == true then candidates[#candidates + 1] = candidate end
            end
        end
        if #candidates ~= 1 then
            result.reason = #candidates > 1 and "ALTITUDE_SENSOR_AMBIGUOUS" or "ALTITUDE_SENSOR_MISSING"
            return result
        end
        name = candidates[1]
    end
    result.source = name
    local typeOk, matches = callApi(api, "hasType", name, "altitude_sensor")
    local methods = methodSet(api, name)
    if not typeOk or matches ~= true or not methods or not methods.getHeight then
        result.reason = "ALTITUDE_SENSOR_METHOD_OR_TYPE_MISSING"
        return result
    end
    local height, valid, reason = value(api, name, "getHeight", "number")
    if not valid then result.reason = "ALTITUDE_SENSOR_INVALID"; result.detail = reason; return result end
    result.valid = true
    result.sensorWorldY = height
    result.lowestPointWorldY = height - definition.lowestPointOffsetBlocks
    result.lowestPointOffsetBlocks = definition.lowestPointOffsetBlocks
    if definition.includeVerticalSpeed~=false and methods.getVerticalSpeed then
        local speed, speedValid = value(api, name, "getVerticalSpeed", "number")
        result.verticalSpeedValid = speedValid
        if speedValid then result.verticalSpeed = speed end
    end
    return result
end

-- Summary: Construct the read-only lift-side facade for the configured corner network.
-- Routes through the selected wired modem (back by default) and excludes local peripherals.
function Endpoint.remoteLiftPeripheral(config)
    local side = config and config.providerDiscovery and config.providerDiscovery.networkSide or "back"
    return makeRemotePeripheralApi(basePeripheralApi, {side}, false)
end

Endpoint.callApi = callApi
Endpoint.callPeripheral = callPeripheral
Endpoint.methodSet = methodSet
Endpoint.value = value

Endpoint.remotePeripheralApi = makeRemotePeripheralApi
Endpoint.loadConfig = loadConfig
Endpoint.readJSON = readJSON
Endpoint.saveJSON = saveJSON
Endpoint.copy = copy
-- Summary: Construct an independent transmission adapter with its own peripheral binding state.
-- Reads the current peripheral API; returns operations without writing any drive target.
Endpoint.newThrust = buildThrustAdapter
return Endpoint
