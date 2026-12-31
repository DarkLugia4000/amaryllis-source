-- Section: Display transport | Compact cached fields for heading instruments.
-- Information heading transport v1
-- Only the fields consumed by the heading displays' snapshot sanitizer.
-- The navigation bridge continues receiving the complete core snapshot.
local Payload={}
-- Section: Display transport | Compact cached fields for heading instruments.
-- Summary: Copy the specified bounded scalar fields into a transport view.
local function pick(source,keys)
    local out={};if type(source)~="table" then return out end
    for _,key in ipairs(keys) do
        local v=source[key]
        if type(v)=="number" or type(v)=="boolean" then out[key]=v
        elseif type(v)=="string" then out[key]=v:sub(1,2048) end
    end
    return out
end
-- Summary: Build the compact cached status packet consumed by heading displays.
function Payload.heading(state)
    local result=pick(state,{"seq","updatedAt","anchor","authorityReady","dataFresh","displayStale","stale","valid","vesselValid"})
    local fields={"altitude","heading","pitch","roll","verticalSpeed","forwardSpeed","mass"}
    local vessel=state.vessel or {}
    result.vessel=pick(vessel,{"valid","reason","sampleAgeSeconds","altitudeSource","headingSource","altitudeUnit"})
    if type(vessel.sources)=="table" then result.vessel.sourceMode=vessel.sources.mode end
    if type(vessel.validFields)=="table" then result.vessel.validFields=pick(vessel.validFields,fields) end
    for _,field in ipairs(fields) do
        result.vessel[field]=vessel[field];result.vessel[field.."Valid"]=vessel[field.."Valid"]
    end
    result.targets=pick(state.targets,{"altitude","heading","speed"})
    if type(state.modes)=="table" then result.modes=pick(state.modes,{"heading","throttle","altitude"}) end
    if type(state.effectiveModes)=="table" then
        result.effectiveModes=pick(state.effectiveModes,{"heading","throttle","altitude"})
    end
    if type(state.thrust)=="table" and type(state.thrust.headingControl)=="table" then
        result.thrust={headingControl=pick(state.thrust.headingControl,{"measuredYawRate","targetYawRate"})}
    end
    local thrust=type(state.thrust)=="table" and state.thrust or {}
    local settings=type(state.settings)=="table" and state.settings.thrust or nil
    result.propulsion=pick(thrust,{"mode"})
    local request=pick(thrust.request,{"manualAcceleration","directRpm"})
    -- Pilot selectors stay at zero while the anchor owns the drives. Engine readbacks
    -- continue to report the actual braking and position corrections.
    local anchored=type(state.anchorControl)=="table" and state.anchorControl.active==true
    result.propulsion.manualAcceleration=anchored and 0 or request.manualAcceleration
    if type(settings)=="table" and (settings.directRpmVerified==true or settings.directRpmCalibrationAvailable==true) then
        result.propulsion.directRpm=anchored and 0 or request.directRpm
    end
    if type(state.autopilot)=="table" then
        local ap=state.autopilot
        result.autopilot=pick(ap,{"active","distance","crossTrack","cruiseSpeed","requestedSpeed","requestedHeading","state","displayState","reason",
            "routeHeading","primaryIdle"})
        local route=type(ap.route)=="table" and ap.route or {}
        local entry=type(route.entries)=="table" and route.entries[route.index or 1]
        if type(entry)=="table" and type(entry.name)=="string" then
            result.autopilot.route={index=1,entries={{name=entry.name:sub(1,40)}}}
        end
    end
    if type(state.lateralControl)=="table" then result.lateralControl=pick(state.lateralControl,{"active","mode","offset","remaining","sidewaysSpeed","state"}) end
    if type(state.systemsStartup)=="table" then result.systemsStartup=pick(state.systemsStartup,{"active","phase","displayPhase","abortReason"}) end
    if type(state.altitudeControl)=="table" then result.altitudeControl=pick(state.altitudeControl,{"enabled","ceiling"}) end
    if type(state.assembly)=="table" then result.assembly=pick(state.assembly,{"state","reason"}) end
    if type(state.fleetBoot)=="table" then result.fleetBoot=pick(state.fleetBoot,{"ready","phase","current","completed","total","reason"}) end
    return result
end
return Payload
