-- Section: Vertical control | Altitude demand, speed feedback and gas allocation.
local Mathx=require("avionics.mathx")
local PID=require("avionics.pid")
local Registry=require("avionics.config_registry")
local LiftModel=require("avionics.flight.lift_model")
local finite,clamp=Mathx.finite,Mathx.clamp
local airPressure=LiftModel.airPressure
local configuredProviderStrength=LiftModel.providerStrength
local copyMaps=LiftModel.copyMaps
local steamCount=LiftModel.steamCount
local QUADS={"FL","FR","BL","BR"}
local Vertical={LAUNCH_LEVEL_TOLERANCE_BLOCKS=1.5}

-- Ground starts track the live selector throughout pitch capture.
local function controlAltitude(s)
    return s.forceLevelY or s.launchLevelTarget or s.target
end

-- Summary: Bind altitude and vertical speed controllers to the live gains.
function Vertical.new(config)
    return setmetatable({config=config,outer=config and PID.new(config.altitude_pid),
        inner=config and PID.new(config.vertical_speed_pid)},{__index=Vertical})
end

-- Summary: Capture both PID integrals before applying downstream target limits.
function Vertical:integrals()
    return self.outer.i,self.inner.i
end

-- Summary: Restore integrals after saturation without changing derivative or measurement history.
function Vertical:restoreIntegrals(outer,inner)
    self.outer.i=outer
    self.inner.i=inner
end

-- Summary: Return current demand and feedback for synchronous status consumers.
function Vertical:diagnostics()
    return self.verticalTarget,self.effort,self.outer and self.outer.i,self.inner and self.inner.i
end

local SYSTEMS_TARGET_TOLERANCE_BLOCKS=1
local SYSTEMS_ACK_TIMEOUT_SECONDS=12
Vertical.SYSTEMS_ACK_TIMEOUT_SECONDS=SYSTEMS_ACK_TIMEOUT_SECONDS
local SYSTEMS_RAMP_FRACTION_PER_SECOND=0.02
local SYSTEMS_FAST_RELEASE_FRACTION_PER_SECOND=0.12
local SYSTEMS_RELEASE_RAMP_FRACTION_PER_SECOND=SYSTEMS_RAMP_FRACTION_PER_SECOND
local SYSTEMS_FAST_FILL_TAPER_FRACTION=0.8
local SYSTEMS_FAST_FILL_STOP_FRACTION=0.98
local SYSTEMS_STARTUP_CONTROL_HORIZON_SECONDS=30
local SYSTEMS_STARTUP_SPEED_RAMP_SECONDS=60
local SYSTEMS_MAX_SLEW_CATCHUP_SECONDS=3
Vertical.SYSTEMS_MAX_SLEW_CATCHUP_SECONDS=SYSTEMS_MAX_SLEW_CATCHUP_SECONDS

local function startupRampSeconds(config)
    return Registry.startupNumber(config,"startup_acceleration_seconds")
end
local function startupLookaheadSeconds(config)
    return Registry.startupNumber(config,"startup_braking_lookahead_seconds")
end
local function ceilingRiseRates(config)
    local soft=Registry.startupNumber(config,"ceiling_soft_start_rate")
    local normal=math.max(soft,Registry.startupNumber(config,"ceiling_rise_rate"))
    local fast=math.max(normal,Registry.startupNumber(config,"ceiling_fast_rate"))
    return soft,normal,fast
end
local function systemsStartupControlHorizon(config,onset,sampleSeconds)
    local sample=finite(sampleSeconds) and math.max(0,sampleSeconds) or 0
    return math.max(startupLookaheadSeconds(config),
        finite(onset) and math.max(0,onset)*2 or 0,sample)
end
local function systemsStartupEnvelopeHorizon(onset,sampleSeconds)
    local sample=finite(sampleSeconds) and math.max(0,sampleSeconds) or 0
    return math.max(6,finite(onset) and math.max(0,onset)*3 or 0,sample)
end
local function systemsStartupNominalSpeed(config)
    local speed=config and config.startup_max_vertical_speed
    if finite(speed) and speed>0 then return speed end
    speed=config and config.max_vertical_speed
    return finite(speed) and speed>0 and speed or 1
end
local function systemsStartupSpeedLimit(config)
    local limit=config and config.startup_vertical_speed_limit
    if finite(limit) and limit>0 then return limit end
    local legacy=config and config.max_vertical_speed
    if not finite(legacy) or legacy<=0 then legacy=1 end
    return legacy+1
end
-- Section: Systems control | Startup, measured dynamics and bounded provider demand.
-- Summary: Bound startup acceleration using configured limits and measured command/response delay.
local function systemsStartupAcceleration(config,lag,sampleSeconds,ackWaitSeconds)
    local nominal=systemsStartupNominalSpeed(config)
    -- Earn nominal startup speed over a fixed conservative physical horizon,
    -- extended when measured vessel response is slower. Certification dwell
    -- settings do not determine the takeoff curve.
    local horizon=math.max(startupRampSeconds(config),
        finite(lag) and math.max(0,lag)*2 or 0)
    if finite(sampleSeconds) and sampleSeconds>0 and finite(ackWaitSeconds) and
        ackWaitSeconds>sampleSeconds*1.5 then
        -- A command that is only applied after a multi-sample ACK wait cannot
        -- safely use the fast-ACK acceleration budget. Scale the existing
        -- ramp horizon by the observed command cadence, bounded by the ACK
        -- timeout, while leaving nominal and hard vertical-speed limits alone.
        local cadence=clamp((ackWaitSeconds+sampleSeconds)/sampleSeconds,1,
            (SYSTEMS_ACK_TIMEOUT_SECONDS+sampleSeconds)/sampleSeconds)
        horizon=math.max(horizon,startupRampSeconds(config)*cadence)
    end
    return nominal/horizon
end
local function systemsStartupSpeedRampHorizon(config,lag,sampleSeconds,ackWaitSeconds)
    local nominal=systemsStartupNominalSpeed(config)
    local acceleration=systemsStartupAcceleration(config,lag,sampleSeconds,ackWaitSeconds)
    return math.max(systemsStartupControlHorizon(config,lag,sampleSeconds),nominal/math.max(acceleration,0.0001))
end
-- Summary: Project the lift-to-weight support ratio over the measured response horizon.
local function systemsProjectedSupportRatio(actual,rate,horizon,supportDemand)
    if not finite(actual) then return nil end
    local future=actual
    if finite(rate) and finite(horizon) and horizon>0 then
        future=actual+rate*horizon
        if rate>0 and finite(supportDemand) then
            -- Let measured fill progress forecast through hover demand, with
            -- one continuous post-demand ceiling. Capping only while actual
            -- support is below demand creates a jump at the crossing that
            -- can flip the speed governor every sample.
            future=math.max(actual,math.min(future,supportDemand+rate*horizon))
        end
    end
    return future
end
-- Summary: Estimate climb distance from current velocity and the observed lift response.
local function systemsProjectedClimbDistance(v,state,horizon,gravity,supportDemand)
    local rise=finite(v and v.verticalSpeed) and math.max(0,v.verticalSpeed) or 0
    if not finite(horizon) or horizon<=0 then return 0 end
    local actual=state and state.actualRatio
    local rate=state and (finite(state.projectedLiftRate) and state.projectedLiftRate or state.liftRate)
    local drag=state and state.verticalDragEstimate
    local acceleration
    if finite(actual) and finite(rate) and finite(gravity) and gravity>0 then
        local future=systemsProjectedSupportRatio(actual,rate,horizon,supportDemand)
        local meanSupport=(actual+future)*0.5
        drag=finite(drag) and math.max(0,drag) or 0
        acceleration=gravity*(meanSupport-1)-drag*rise
    elseif state and finite(state.verticalAccelerationRaw) then
        acceleration=state.verticalAccelerationRaw
    elseif state and finite(state.verticalAcceleration) then
        acceleration=state.verticalAcceleration
    end
    if not finite(acceleration) then return rise*horizon end
    local distance=rise*horizon+0.5*acceleration*horizon*horizon
    if acceleration<0 and rise>0 then
        local stopTime=rise/(-acceleration)
        if horizon>=stopTime then
            -- After the vertical speed reaches zero the vessel does not
            -- travel the negative portion of the constant-acceleration
            -- parabola. Keep the full ascent to the peak for any longer
            -- prediction horizon.
            distance=rise*rise/(2*-acceleration)
        end
    end
    return math.max(0,distance)
end
-- Keep the pure trajectory projection available to deterministic controller
-- regressions, including stopping-time horizons that outlast the ascent.
Vertical._systemsProjectedClimbDistance=systemsProjectedClimbDistance
Vertical._systemsProjectedSupportRatio=systemsProjectedSupportRatio
local function systemsSupportProgress(actualRatio,targetRatio)
    if not finite(actualRatio) or actualRatio<=0 then return 0 end
    local target=finite(targetRatio) and math.max(targetRatio,0.05) or 1
    local x=clamp(actualRatio/target,0,1)
    return x*x*(3-2*x)
end
-- Summary: Sum configured bulk-vent ceilings across the selected target maps.

function Vertical:systemsHoverFeedForward(io,s,now)
    local vessel=io.vessel or {}
    local gravity=vessel.environment and vessel.environment.gravity and
        math.abs(vessel.environment.gravity.y)
    local pressure=airPressure(vessel)
    if not finite(vessel.mass) or vessel.mass<=0 or not finite(gravity) or gravity<=0 or
        not pressure then return nil,"MASS / GRAVITY / PRESSURE UNAVAILABLE" end
    local strengths=self.config and self.config.verified_gas_lift_strengths
    if type(strengths)~="table" then return nil,"VERIFIED GAS LIFT STRENGTHS UNAVAILABLE" end
    local mixedLift,bulkOutput,bulkCeiling=0,0,0
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        if not node or not io:nodeFresh(q,now) then return nil,q.." BULK DATA STALE" end
        local balloon=node.balloon or {}
        if balloon.gasMixValid~=true or type(balloon.gasMix)~="table" then
            return nil,q.." GAS MIX UNAVAILABLE"
        end
        for gas,amount in pairs(balloon.gasMix) do
            if type(gas)~="string" or not finite(amount) or amount<0 then
                return nil,q.." GAS MIX INVALID"
            end
            if amount>0 then
                local strength=strengths[gas]
                if not finite(strength) or strength<=0 then return nil,"LIFT STRENGTH UNVERIFIED FOR "..gas end
                mixedLift=mixedLift+amount*strength
            end
        end
        for name,provider in pairs(node.providers or {}) do
            if provider.controlRole=="bulk" then
                if provider.gasTypeValid~=true or type(provider.gasType)~="string" or
                    not finite(strengths[provider.gasType]) or strengths[provider.gasType]<=0 then
                    return nil,q.." PROVIDER "..name.." GAS STRENGTH UNAVAILABLE"
                end
                if provider.gasOutputValid~=true or not finite(provider.gasOutput) or provider.gasOutput<0 or
                    not finite(provider.targetAmount) or provider.targetAmount<0 then
                    return nil,q.." PROVIDER "..name.." OUTPUT / CEILING UNAVAILABLE"
                end
                bulkOutput=bulkOutput+provider.gasOutput*strengths[provider.gasType]
                bulkCeiling=bulkCeiling+provider.targetAmount*strengths[provider.gasType]
            end
        end
    end
    if mixedLift<=0 then return nil,"POSITIVE VERIFIED ENVELOPE LIFT REQUIRED" end
    -- Pressure scales raw lift; gravity cancels against vessel weight.
    -- Keep the gravity prerequisite above for the downstream dynamics model.
    local requiredLift=vessel.mass/pressure
    local currentSupportRatio=mixedLift*pressure/vessel.mass
    local feedForward={source="VERIFIED MASS / PRESSURE / GAS MIX / BULK OUTPUT",
        targetSupportRatio=1,currentSupportRatio=currentSupportRatio,
        requiredRawLift=requiredLift,measuredRawLift=mixedLift,
        bulkLiftOutput=bulkOutput,bulkLiftCeiling=bulkCeiling,
        bulkOutputPerCeiling=bulkCeiling>0 and bulkOutput/bulkCeiling or nil}
    s.hoverFeedForward=feedForward
    return feedForward
end

-- Summary: Calculate projected support error, correction direction and control horizons.
local function systemsSupportDemand(self,io,s,dt,desiredRatio,actualRatio,now,slewDt)
    slewDt=finite(slewDt) and slewDt>0 and math.min(slewDt,SYSTEMS_MAX_SLEW_CATCHUP_SECONDS) or dt
    local tolerance=self.config.lift_balance_tolerance_fraction or 0.2
    local gravity=math.abs(io.vessel.environment.gravity.y)
    local responseSeconds=math.max(self.config.hover_capture_seconds or 5,1)
    local hoverSpeed=self.config.hover_max_vertical_speed or 0.2
    local state=s.dynamics or {}
    local lag=s.responseLagSeconds
    local v=io.vessel
    local maxVs=s.phase=="MAIN_LIFT" and systemsStartupNominalSpeed(self.config) or
        (self.config.max_vertical_speed or 1)
    -- Keep the lift deadband narrow enough that the commanded ratio can still
    -- correct vertical-speed errors inside the hover capture band.
    local releaseDelay=0
    if s.phase=="MAIN_LIFT" and actualRatio>desiredRatio and actualRatio>0 then
        -- Predict the ceiling slew needed to reduce the current measured lift.
        -- Ceiling travel and envelope fill both continue after a control batch,
        -- so include both in the response horizon used for braking.
        local reduction=clamp((actualRatio-desiredRatio)/actualRatio,0,1)
        releaseDelay=reduction/math.max(SYSTEMS_RELEASE_RAMP_FRACTION_PER_SECOND,0.001)
    end
    local startupHorizon=s.phase=="MAIN_LIFT" and
        systemsStartupControlHorizon(self.config,lag,state.sampleSeconds) or lag
    local supportProjectionHorizon=math.max(finite(state.sampleSeconds) and state.sampleSeconds or 0,
        finite(lag) and lag or 0)
    local deadbandHorizon=s.phase=="MAIN_LIFT" and startupHorizon or responseSeconds
    local deadband=math.max(0.0001,math.min(tolerance*0.005,
        hoverSpeed/(gravity*math.max(deadbandHorizon or responseSeconds,1))*0.25))
    local controlRatio=actualRatio
    local forecastLiftRate=finite(state.projectedLiftRate) and state.projectedLiftRate or state.liftRate
    if startupHorizon and startupHorizon>0 and finite(forecastLiftRate) then
        -- Project measured support during both acquisition and the normal HOLD
        -- handoff. The same continuous envelope prevents a delayed plant from
        -- accumulating repeated ceiling increases while current lift catches up.
        controlRatio=systemsProjectedSupportRatio(actualRatio,forecastLiftRate,
            supportProjectionHorizon+releaseDelay,desiredRatio) or actualRatio
    end
    local error=desiredRatio-controlRatio
    local direction=error>deadband and 1 or (error< -deadband and -1 or 0)
    -- Keep each batch's ceiling correction proportional to the measured
    -- support error and the live ceiling. Do not bake the test plant's
    -- nonlinear response curve into production control.
    local correctionFraction=clamp(math.abs(desiredRatio-controlRatio)/
        math.max(desiredRatio,0.05),0,1)
    local sampleSeconds=finite(state.sampleSeconds) and math.max(state.sampleSeconds,0.1) or 0.5
    local appliedCommandAge=now-(s.lastTargetAppliedAt or s.lastTargetCommandAt or now)
    local envelopeHorizon=systemsStartupEnvelopeHorizon(lag,state.sampleSeconds)
    if s.phase=="MAIN_LIFT" and startupHorizon and controlRatio>desiredRatio and actualRatio<desiredRatio and
        finite(v.verticalSpeed) and v.verticalSpeed<=(self.config.hover_max_vertical_speed or 0.2) and
        finite(v.altitude) and finite(controlAltitude(s)) and controlAltitude(s)>v.altitude then
        -- A forecast may show that the current ceiling is still filling toward
        -- hover support. While actual lift is below demand and the vessel has
        -- not begun a controlled climb, hold the ceiling and let that measured
        -- fill response arrive instead of reversing the ramp abruptly.
        direction=0
    end
    if s.phase=="MAIN_LIFT" and direction>0 then
        local requestedSpeed=finite(self.verticalTarget) and self.verticalTarget or 0
        local requestedAcceleration=s.lastRequestedAcceleration
        local measuredAcceleration=state.verticalAccelerationRaw
        local accelerationSatisfied=finite(requestedAcceleration) and finite(measuredAcceleration) and
            (measuredAcceleration>=requestedAcceleration or
             (requestedAcceleration<0 and finite(v.verticalSpeed) and v.verticalSpeed>requestedSpeed))
        local supportSatisfied=actualRatio>=desiredRatio-deadband and finite(v.verticalSpeed) and
            v.verticalSpeed>=requestedSpeed
        if supportSatisfied or accelerationSatisfied then
            -- A delayed lift-rate forecast can ask for another upward batch
            -- after actual support/speed already satisfy the command. Hold the
            -- current ceiling until measured acceleration falls behind the
            -- requested motion; genuine positive speed error with support
            -- below demand remains eligible for an upward correction.
            direction=0
        end
    end
    s.lastSupportCorrectionFraction=correctionFraction
    s.lastSupportCorrectionDirection=direction
    s.lastCeilingSlewSeconds=slewDt
    return {
        slewDt=slewDt,
        tolerance=tolerance,
        gravity=gravity,
        responseSeconds=responseSeconds,
        hoverSpeed=hoverSpeed,
        state=state,
        lag=lag,
        v=v,
        maxVs=maxVs,
        releaseDelay=releaseDelay,
        startupHorizon=startupHorizon,
        supportProjectionHorizon=supportProjectionHorizon,
        deadband=deadband,
        controlRatio=controlRatio,
        error=error,
        direction=direction,
        correctionFraction=correctionFraction,
        sampleSeconds=sampleSeconds,
        appliedCommandAge=appliedCommandAge,
        envelopeHorizon=envelopeHorizon,
        forecastLiftRate=forecastLiftRate,
        desiredRatio=desiredRatio,
        actualRatio=actualRatio,
    }
end

-- Summary: Calculate altitude, vertical-speed and lift headroom plus release urgency.
local function systemsBrakingBudgets(self,s,demand)
    local state = demand.state
    local lag = demand.lag
    local v = demand.v
    local gravity = demand.gravity
    local startupHorizon = demand.startupHorizon
    local responseSeconds = demand.responseSeconds
    local hoverSpeed = demand.hoverSpeed
    local maxVs = demand.maxVs
    local releaseDelay = demand.releaseDelay
    local forecastLiftRate = demand.forecastLiftRate
    local supportProjectionHorizon = demand.supportProjectionHorizon
    local desiredRatio = demand.desiredRatio
    local actualRatio = demand.actualRatio
    local controlRatio = demand.controlRatio
    local deadband = demand.deadband
    -- An observed lag remains useful for braking during a temporary supply
    -- step. Supply instability blocks upward boost, but should not erase the
    -- measured stopping horizon.
    local altitudeBudget,verticalBudget,liftBudget=0,0,0
    local releaseUrgency=0
    local forecastOnlyRelease=false
    if startupHorizon and startupHorizon>0 and finite(v.altitude) and finite(v.verticalSpeed) then
        local response=math.max(self.config.hover_capture_seconds or 5,1)
        local rise=math.max(0,v.verticalSpeed)
        local controlDelay=(s.phase=="MAIN_LIFT" and
            systemsStartupEnvelopeHorizon(lag,state.sampleSeconds) or
            math.max(6,finite(lag) and lag or 0,finite(state.sampleSeconds) and state.sampleSeconds or 0))+releaseDelay
        local projectedY=v.altitude+systemsProjectedClimbDistance(v,state,controlDelay,gravity,desiredRatio)
        local brakeAcceleration=s.phase=="MAIN_LIFT" and systemsStartupAcceleration(self.config,lag,
            state.sampleSeconds,s.lastAckWaitSeconds) or maxVs/response
        local commandInterval=finite(state.sampleSeconds) and math.max(0,state.sampleSeconds) or 0
        local brakingResponse=s.phase=="MAIN_LIFT" and startupHorizon or
            (finite(lag) and lag or response)
        local stoppingDistance=rise*rise/(2*math.max(brakeAcceleration,0.01))+rise*(brakingResponse+commandInterval)
        local altitudeMargin=s.phase=="MAIN_LIFT" and hoverSpeed*response or maxVs*response
        local altitudeScale=s.phase=="MAIN_LIFT" and math.max(hoverSpeed*response,1) or
            math.max(maxVs*response,1)
        local remaining=(controlAltitude(s) or v.altitude)-projectedY-stoppingDistance-altitudeMargin
        altitudeBudget=clamp(remaining/altitudeScale,0,1)
        verticalBudget=clamp((maxVs*0.5-rise)/math.max(maxVs*0.5,0.01),0,1)
        local projectedRatio=systemsProjectedSupportRatio(actualRatio,forecastLiftRate,
            supportProjectionHorizon+releaseDelay,desiredRatio) or actualRatio
        liftBudget=clamp((desiredRatio-projectedRatio)/math.max(desiredRatio-1,deadband*4),0,1)
        if state.complete and state.outputsValid and state.efficienciesValid then
            local measuredLiftUrgency=clamp((actualRatio-desiredRatio)/
                math.max(desiredRatio-1,0.02),0,1)
            releaseUrgency=math.max(1-altitudeBudget,1-verticalBudget,measuredLiftUrgency)
        end
        local nominal=systemsStartupNominalSpeed(self.config)
        local remainingTarget=(controlAltitude(s) or v.altitude)-v.altitude
        if s.phase=="MAIN_LIFT" and actualRatio<desiredRatio and controlRatio>desiredRatio and
            rise<nominal*0.5 and remainingTarget>maxVs*response then
            -- Linear projection can cross demand while the vessel is still
            -- well below neutral lift. Use its distance beyond demand to ask
            -- for a small, proportional ceiling correction, not the full
            -- altitude/vertical braking release. Once lift or climb is
            -- actually excessive, the regular braking urgency applies.
            forecastOnlyRelease=true
            releaseUrgency=clamp((controlRatio-desiredRatio)/
                math.max(desiredRatio-1,deadband*4),0,1)
        end
    end
    return altitudeBudget,verticalBudget,liftBudget,releaseUrgency,forecastOnlyRelease
end

-- Summary: Track demonstrated acquisition motion and its permitted acceleration progress.
local function systemsMotionProgress(self,s,demand,now)
    local state = demand.state
    local lag = demand.lag
    local v = demand.v
    local desiredRatio = demand.desiredRatio
    local actualRatio = demand.actualRatio
    local maxVs = demand.maxVs
    local startupProgress=1
    local startupMotionProgress=1
    if s.phase=="MAIN_LIFT" then
        local supportTarget=(s.hoverFeedForward and s.hoverFeedForward.targetSupportRatio) or desiredRatio
        local nominal=systemsStartupNominalSpeed(self.config)
        local speedProgress=clamp(1-math.max(0,v.verticalSpeed)/math.max(nominal*0.75,0.01),0,1)
        local accelerationLimit=systemsStartupAcceleration(self.config,lag,state.sampleSeconds,s.lastAckWaitSeconds)
        local accelerationProgress=clamp(1-math.max(0,state.verticalAcceleration or 0)/
            math.max(accelerationLimit,0.01),0,1)
        if state.supplyStep then
            s.acquisitionMotionSamples=0
            s.acquisitionMotionReadyAt=nil
            s.acquisitionMotionLostAt=nil
        elseif finite(v.verticalSpeed) and v.verticalSpeed>0.1 then
            s.acquisitionMotionSamples=(s.acquisitionMotionSamples or 0)+1
            s.acquisitionMotionLostAt=nil
        else
            s.acquisitionMotionSamples=0
            -- Brief deceleration or a hover capture does not erase response
            -- already demonstrated by the vessel. Invalidate that proof only
            -- after support is measurably lost for a full response horizon
            -- while the selected target still calls for a meaningful climb.
            local responseHorizon=systemsStartupControlHorizon(self.config,lag,state.sampleSeconds)
            local meaningfulClimb=finite(controlAltitude(s)) and finite(v.altitude) and
                controlAltitude(s)-v.altitude>maxVs*math.max(self.config.hover_capture_seconds or 5,1)
            local supportLost=finite(actualRatio) and actualRatio<math.min(0.98,supportTarget-0.02)
            if s.acquisitionMotionReadyAt and meaningfulClimb and supportLost then
                s.acquisitionMotionLostAt=s.acquisitionMotionLostAt or now
                if now-s.acquisitionMotionLostAt>=responseHorizon then
                    s.acquisitionMotionReadyAt=nil
                    s.acquisitionMotionLostAt=nil
                end
            else
                s.acquisitionMotionLostAt=nil
            end
        end
        if s.acquisitionMotionSamples>=3 then
            s.acquisitionMotionReadyAt=s.acquisitionMotionReadyAt or now
        end
        startupMotionProgress=0
        if s.acquisitionMotionReadyAt then
            startupMotionProgress=clamp((now-s.acquisitionMotionReadyAt)/
                systemsStartupSpeedRampHorizon(self.config,lag,state.sampleSeconds,s.lastAckWaitSeconds),0,1)
        end
        startupProgress=math.min(systemsSupportProgress(actualRatio,supportTarget),
            speedProgress,accelerationProgress,startupMotionProgress)
    end
    return startupProgress,startupMotionProgress
end

-- Summary: Allocate per-provider ceiling changes, trim and fractional correction remainders within current limits.
local function systemsProviderTargets(self,io,s,demand,now,trim)
    local state = demand.state
    local lag = demand.lag
    local v = demand.v
    local slewDt = demand.slewDt
    local tolerance = demand.tolerance
    local gravity = demand.gravity
    local hoverSpeed = demand.hoverSpeed
    local maxVs = demand.maxVs
    local desiredRatio = demand.desiredRatio
    local actualRatio = demand.actualRatio
    local error = demand.error
    local direction = demand.direction
    local correctionFraction = demand.correctionFraction
    local sampleSeconds = demand.sampleSeconds
    local appliedCommandAge = demand.appliedCommandAge
    local envelopeHorizon = demand.envelopeHorizon
    local deadband = demand.deadband
    local altitudeBudget = demand.altitudeBudget
    local verticalBudget = demand.verticalBudget
    local liftBudget = demand.liftBudget
    local releaseUrgency = demand.releaseUrgency
    local forecastOnlyRelease = demand.forecastOnlyRelease
    local startupProgress = demand.startupProgress
    local startupMotionProgress = demand.startupMotionProgress
    local remainders = demand.remainders
    -- Summary: Calculate a bounded provider change from measured support error and actuator limits.
    local function supportStepFor(q,name,available)
        local quadrant=remainders[q]
        if not quadrant then quadrant={};remainders[q]=quadrant end
        local entry=quadrant[name]
        if not entry then entry={direction=direction,remainder=0};quadrant[name]=entry end
        if direction==0 then return 0 end
        if entry.direction~=direction then
            if entry.direction~=0 then entry.remainder=0 end
            entry.direction=direction
        end
        if available<=0 then entry.remainder=0;return 0 end
        local budget=available*correctionFraction+clamp(entry.remainder or 0,0,0.999999)
        local whole=math.min(available,math.floor(budget))
        entry.remainder=math.max(0,budget-whole)
        return whole
    end
    local maps={};local allAtMaximum=direction>0
    local demandProgress,capacityProgress,capacityLimited={},{},{}
    local fastBoost={}
    local correctionBand=math.max(deadband*4,0.005)
    local commandCadence=finite(s.lastAckWaitSeconds) and math.max(sampleSeconds,
        s.lastAckWaitSeconds+sampleSeconds) or sampleSeconds
    local actualSupportError=math.abs(actualRatio-desiredRatio)
    local rawAcceleration=state.verticalAccelerationRaw
    local responseSettled=finite(rawAcceleration) and
        math.abs(rawAcceleration)<=math.max(0.02,gravity*0.005)
    local slowAckCorrection=direction~=0 and finite(s.lastAckWaitSeconds) and
        s.lastAckWaitSeconds>sampleSeconds*1.5 and envelopeHorizon>0 and
        state.complete and state.outputsValid and state.efficienciesValid and state.supplyStep~=true and
        finite(v.verticalSpeed) and math.abs(v.verticalSpeed)<=hoverSpeed and responseSettled and
        actualSupportError<=correctionBand and math.abs(actualRatio-1)<=math.max(0.02,correctionBand) and
        releaseUrgency<0.5
    if slowAckCorrection then
        -- A slow command cadence repeats a small near-neutral correction only
        -- once per actuator ACK, while the fill response spans many seconds.
        -- Apply the same measured response-share to increase and decrease
        -- corrections in this settled regime. Excess lift, unsafe climb,
        -- rising acceleration, and high vertical speed keep full release.
        local responseShare=clamp((math.max(0,appliedCommandAge)+commandCadence)/
            (envelopeHorizon+commandCadence),0,1)
        local proximity=clamp(1-actualSupportError/correctionBand,0,1)
        correctionFraction=correctionFraction*(1-proximity*(1-responseShare))
    end
    for _,q in ipairs(QUADS) do
        maps[q]={}
        local quadrant=state.quadrants and state.quadrants[q] or {}
        local quadrantHasHeadroom=false
        for name,provider in pairs(io.nodes[q].providers) do
            if provider.controlRole=="bulk" and s.currentTargets[q][name]<provider.maxTarget then
                quadrantHasHeadroom=true
                break
            end
        end
        local quadrantReleaseUrgency=releaseUrgency
        local projectedFill
        if lag and finite(quadrant.fillFraction) then
            local fillRate=math.max(0,quadrant.fillRate or 0)
            projectedFill=quadrant.fillFraction+fillRate*lag/math.max(quadrant.capacity or 1,0.000001)
            capacityProgress[q]=projectedFill
        end
        local fillBudget=1
        if projectedFill then
            fillBudget=clamp((SYSTEMS_FAST_FILL_STOP_FRACTION-projectedFill)/
                (SYSTEMS_FAST_FILL_STOP_FRACTION-SYSTEMS_FAST_FILL_TAPER_FRACTION),0,1)
            if state.complete and state.outputsValid and state.efficienciesValid then
                quadrantReleaseUrgency=math.max(quadrantReleaseUrgency,1-fillBudget)
            end
            local node=io.nodes[q];local measuredLift=node and node.balloon and node.balloon.lift
            local requiredPerQuad=io.vessel.mass*desiredRatio/(4*airPressure(io.vessel))
            if projectedFill>=SYSTEMS_FAST_FILL_TAPER_FRACTION and finite(measuredLift) and measuredLift<requiredPerQuad then
                capacityLimited[q]=true
            end
        end
        demandProgress[q]=clamp((quadrant.lift or 0)*4*airPressure(io.vessel)/io.vessel.mass,0,2)
        for name,p in pairs(io.nodes[q].providers) do
            local value=s.currentTargets[q][name]
            if p.controlRole=="bulk" then
                local applied=s.coarseTrimApplied and s.coarseTrimApplied[q] and
                    s.coarseTrimApplied[q][name]
                if finite(applied) then value=value-applied end
                local floor=p.minimumNonzeroTarget or 50
                local maximum=p.maxTarget
                    local demandScale=(s.phase=="MAIN_LIFT" or s.phase=="READY") and 0.02 or tolerance
                local magnitude=math.min(1,math.max(0,(math.abs(error)-deadband)/
                    math.max(demandScale,deadband*4,0.01)))
                if direction>0 then
                    local supplySettled=not s.supplyStepAt or (lag and now-s.supplyStepAt>=lag)
                    local fastReady=s.phase=="MAIN_LIFT" and quadrantHasHeadroom and lag and supplySettled and state.supplyStable and state.complete and
                        state.outputsValid and state.efficienciesValid and state.fullEfficiency==true and state.quadrants[q] and
                        projectedFill~=nil and not state.supplyStep
                    -- Neutral support with no vessel motion is the most
                    -- dangerous instant to accelerate filling: the plant may
                    -- still be waiting on envelope lag. Keep the soft startup
                    -- rate until positive motion is observed across multiple
                    -- samples and one further measured response horizon.
                    if s.phase=="MAIN_LIFT" then
                        fastReady=fastReady and startupMotionProgress>=1
                    end
                    local boost=fastReady and math.min(altitudeBudget,verticalBudget,liftBudget,fillBudget,
                        startupProgress) or 0
                    fastBoost[q]=boost
                    local softRate,riseRate,fastRate=ceilingRiseRates(self.config)
                    local rate=riseRate
                    if s.phase=="MAIN_LIFT" then
                        rate=softRate+(riseRate-softRate)*startupProgress
                    end
                    rate=rate+(fastRate-riseRate)*boost
                    local slewScale=maximum
                    if s.phase=="READY" then
                        -- HOLD remains incremental after a restart/recovery
                        -- with no lag estimate. Maximum capacity is not the
                        -- amount currently keeping the vessel near hover.
                        slewScale=math.max(1,value-(p.minimumNonzeroTarget or 50))
                    end
                    local step=math.max(1,math.floor(slewScale*rate*slewDt*magnitude+0.5))
                    local headroom=maximum-value
                    local supportStep=supportStepFor(q,name,value)
                    step=headroom>0 and math.min(step,headroom,supportStep) or 0
                    value=math.min(maximum,value+step)
                elseif direction<0 then
                    local releaseRate=s.phase=="READY" and SYSTEMS_RELEASE_RAMP_FRACTION_PER_SECOND or
                        SYSTEMS_RELEASE_RAMP_FRACTION_PER_SECOND+
                        (SYSTEMS_FAST_RELEASE_FRACTION_PER_SECOND-SYSTEMS_RELEASE_RAMP_FRACTION_PER_SECOND)*
                        clamp(quadrantReleaseUrgency,0,1)
                    -- In HOLD, or with a measured response horizon, slew down
                    -- from the applied ceiling. Using the configured maximum
                    -- as the scale can remove a large share of a much smaller
                    -- live ceiling in a single batch. Unknown-lag legacy
                    -- fixtures retain the maximum-based emergency slew.
                    local floor=p.minimumNonzeroTarget or 50
                    local releaseScale=(s.phase=="READY" or lag) and math.max(1,value-floor) or maximum
                    if forecastOnlyRelease then releaseScale=math.max(1,value-floor) end
                    local step=math.max(1,math.floor(releaseScale*releaseRate*slewDt*magnitude+0.5))
                    local available=value-floor
                    local supportStep=supportStepFor(q,name,available)
                    step=available>0 and math.min(step,available,supportStep) or 0
                    value=math.max(floor,value-step)
                end
                value=clamp(value,floor,maximum)
                if value<maximum then allAtMaximum=false end
            elseif p.controlRole=="fine" and s.baseline and s.baseline[q] then
                local base=s.baseline[q][name] or value
                value=clamp(math.floor(base+(trim[q] or 0)+0.5),
                    p.minimumNonzeroTarget or 5,p.maxTarget)
            end
            maps[q][name]=value
        end
        if fastBoost[q]==nil then fastBoost[q]=0 end
    end
    LiftModel.shareAltitudeStep(self.config,io,s,maps,direction)
    local anyBoost=false
    for _,boost in pairs(fastBoost) do if boost>0 then anyBoost=true;break end end
    return maps,direction,allAtMaximum,{curve=anyBoost and "ALTITUDE-AWARE FAST SLEW" or "CONSERVATIVE FEEDBACK",
        fastBoost=fastBoost,demandProgress=demandProgress,capacityProgress=capacityProgress,capacityLimited=capacityLimited}
end

-- Summary: Allocate bounded provider targets from the requested support ratio and trim corrections.
function Vertical:systemsControlTargets(io,s,dt,desiredRatio,actualRatio,now,slewDt,trim)
    local demand=systemsSupportDemand(self,io,s,dt,desiredRatio,actualRatio,now,slewDt)
    local remainders=s.supportCorrectionRemainders or {}
    s.supportCorrectionRemainders=remainders
    demand.remainders=remainders
    demand.altitudeBudget,demand.verticalBudget,demand.liftBudget,demand.releaseUrgency,demand.forecastOnlyRelease=
        systemsBrakingBudgets(self,s,demand)
    demand.startupProgress,demand.startupMotionProgress=systemsMotionProgress(self,s,demand,now)
    return systemsProviderTargets(self,io,s,demand,now,trim)
end
-- Summary: Describe observed provider-capacity and efficiency limitations during lift acquisition.

local function outerIntegralForDemand(self,targetVs,altitudeError,clearAtTarget)
    local g=self.outer.g
    if not finite(g.ki) or g.ki<=0 or not finite(g.kp) or not finite(g.kd) then return nil end
    local integral=(targetVs-g.kp*altitudeError-g.kd*self.outer.d)/g.ki
    local limit=finite(g.integral_limit) and math.max(0,g.integral_limit) or 0
    -- An opposing integral can strand acquisition short of the target.
    if altitudeError>0 then integral=math.max(0,integral)
    elseif altitudeError<0 then integral=math.min(0,integral)
    elseif clearAtTarget then integral=0 end
    return clamp(integral,-limit,limit)
end

-- Project startup climb through envelope lag and ceiling-release delay.
-- Reads measured support/motion and returns a nonnegative safe climb speed.
-- Both verified-PID and missing-output fallback paths use the same projection.
local function acquisitionBrakingSpeed(config,vessel,s,actualRatio,gravity,horizon,envelopeHorizon)
    local state=s.dynamics or {}
    local releaseDelay=0
    if finite(s.lastDesiredRatio) and actualRatio>s.lastDesiredRatio and actualRatio>0 then
        releaseDelay=clamp((actualRatio-s.lastDesiredRatio)/actualRatio,0,1)/
            math.max(SYSTEMS_RELEASE_RAMP_FRACTION_PER_SECOND,0.001)
    end
    local projectedRise=systemsProjectedClimbDistance(vessel,state,
        envelopeHorizon+releaseDelay,gravity,s.lastDesiredRatio)
    local acceleration=systemsStartupAcceleration(config,s.responseLagSeconds,state.sampleSeconds,s.lastAckWaitSeconds)
    local speedLead=math.max(0,vessel.verticalSpeed)*horizon
    local distance=controlAltitude(s)-vessel.altitude
    local remaining=math.max(0,distance-projectedRise-speedLead)
    local safeSpeed=math.sqrt(2*acceleration*remaining)
    if safeSpeed<0.05 and s.launchLevelTarget and s.launchAirborne and
        distance>Vertical.LAUNCH_LEVEL_TOLERANCE_BLOCKS and
        math.abs(vessel.verticalSpeed)<=0.10 then
        local measured=finite(state.verticalAccelerationRaw) and state.verticalAccelerationRaw or state.verticalAcceleration
        if finite(measured) then
            -- A slow hull below the capture band gets a crawl request only if
            -- measured motion leaves room to brake toward the launch target.
            local measuredRise=math.max(0,vessel.verticalSpeed)*envelopeHorizon+
                0.5*math.max(0,measured)*envelopeHorizon^2
            local measuredRoom=math.max(0,distance-measuredRise-speedLead)
            safeSpeed=math.max(safeSpeed,math.min(0.05,math.sqrt(2*acceleration*measuredRoom)))
        end
    end
    return safeSpeed
end

-- Summary: Limit altitude PID demand for approach, launch ramp and braking.
local function acquisitionVerticalDemand(self,io,s,demand,controls)
    local c = demand.c
    local v = demand.v
    local dt = demand.dt
    local actualRatio = demand.actualRatio
    local now = demand.now
    local commandSlewDt = demand.commandSlewDt
    local maxVs = demand.maxVs
    local responseSeconds = demand.responseSeconds
    local gravity = demand.gravity
    local startupDemand = demand.startupDemand
    local oldOuterI,oldInnerI=self.outer.i,self.inner.i
    -- READY hold lead. A support change takes effect only after the command
    -- ACK and balloon fill (several seconds), so reacting to the present
    -- altitude and speed overshoots both ways: logged 2026-10-20 as a ~20 s,
    -- +/-5 block limit cycle. Steer both loops on values predicted part of
    -- the measured response lag ahead.
    local leadSeconds=0
    if s.phase=="READY" and not startupDemand then
        -- After an airborne start or recovery no response lag has been
        -- measured; estimate it from the measured command ACK wait plus ~2 s
        -- of balloon fill.
        local responseLag=s.responseLagSeconds
        if not finite(responseLag) then
            responseLag=(finite(s.lastAckWaitSeconds) and s.lastAckWaitSeconds or 2.5)+2
        end
        leadSeconds=clamp(responseLag*0.6,0,4)
    end
    local leadDynamics=s.dynamics or {}
    local leadAcceleration=finite(leadDynamics.verticalAcceleration) and
        clamp(leadDynamics.verticalAcceleration,-1,1) or 0
    local leadVs=v.verticalSpeed+leadAcceleration*leadSeconds
    local leadAltitude=v.altitude+(v.verticalSpeed+0.5*leadAcceleration*leadSeconds)*leadSeconds
    s.holdLeadSeconds=leadSeconds
    local desiredVs,outerLimited=self.outer:step(controlAltitude(s),leadAltitude,dt,-maxVs,maxVs)
    -- Names the bound that set this sample's climb command, for the displays.
    local limiter=outerLimited and "MAX CLB" or "ALTITUDE PID"
    -- AP handover (AP:disengage sets controls.altitudeHandover): aim for zero
    -- vertical speed instead of the route's altitude. The outer integral keeps its
    -- pre-handover value; the handover then sets the target to where she settles.
    local verticalStop=s.phase=="READY" and not startupDemand and
        controls and controls.altitudeHandover==true
    if verticalStop then
        desiredVs=0;outerLimited=true;limiter="HANDOVER";self.outer.i=oldOuterI
    end
    local lag=s.responseLagSeconds
    local state=s.dynamics or {}
    local horizon=systemsStartupControlHorizon(c,lag,state.sampleSeconds)
    local envelopeHorizon=systemsStartupEnvelopeHorizon(lag,state.sampleSeconds)
    local hoverSpeed=c.hover_max_vertical_speed or 0.2
    local remainingTarget=controlAltitude(s)-v.altitude
    local holdApproachActive=s.phase=="READY" and not verticalStop and
        math.abs(remainingTarget)<=math.max(4,maxVs*responseSeconds)
    if not holdApproachActive then s.holdApproach=nil end
    if holdApproachActive then
        -- A delayed envelope must begin braking while still on the approach
        -- side of the target. Project the current signed travel over the
        -- response horizon, rather than waiting for the altitude error to
        -- change sign. Bound noisy lag estimates to two response horizons;
        -- a measured ACK wait is still included in full.
        local delay=math.max(responseSeconds,math.min(finite(lag) and lag or 0,responseSeconds*2),
            finite(s.lastAckWaitSeconds) and s.lastAckWaitSeconds or 0,state.sampleSeconds or .5)
        -- Use HOLD's gentle braking authority, not startup acceleration.
        -- Otherwise the stopping-distance governor assumes a faster brake
        -- than the support-demand cap is actually allowed to command.
        local acceleration=maxVs/math.max(SYSTEMS_STARTUP_SPEED_RAMP_SECONDS,responseSeconds,delay,.5)
        local distance=math.abs(remainingTarget)
        local approachSpeed=2*acceleration*distance/
            (math.sqrt((acceleration*delay)^2+2*acceleration*distance)+acceleration*delay)
        local bounded=remainingTarget>0 and clamp(desiredVs,0,approachSpeed) or
            (remainingTarget<0 and clamp(desiredVs,-approachSpeed,0) or 0)
        s.holdApproach={responseSeconds=delay,projectedAltitude=v.altitude+v.verticalSpeed*delay,
            approachVerticalSpeed=approachSpeed,braking=finite(v.verticalSpeed) and
                v.verticalSpeed*(bounded-v.verticalSpeed)<0}
        if math.abs(bounded-desiredVs)>1e-9 then
            desiredVs=bounded;outerLimited=true;limiter="APPROACH"
            self.outer.i=outerIntegralForDemand(self,desiredVs,remainingTarget,true) or oldOuterI
        end
    end
    local approachSupportTolerance=math.max(0.02,hoverSpeed/math.max(gravity*responseSeconds,0.1))
    local captureApproach=startupDemand and remainingTarget>0 and
        remainingTarget<=math.max(3,hoverSpeed*envelopeHorizon) and
        finite(v.verticalSpeed) and math.abs(v.verticalSpeed)<=hoverSpeed and
        math.abs(actualRatio-1)<=approachSupportTolerance
    if captureApproach then
        -- The long startup acceleration horizon is appropriate for shaping a
        -- takeoff, but would reserve the entire final one-to-three blocks as
        -- stopping distance at hover speed. Near a settled target, retain the
        -- measured envelope projection below and use the actual response
        -- horizon for current-speed travel.
        horizon=math.max(state.sampleSeconds or 0.5,finite(lag) and lag or 0)
        desiredVs=math.min(desiredVs,hoverSpeed)
    end
    if startupDemand and remainingTarget<0 and desiredVs>0 then
        -- Do not let a positive altitude-loop integral keep requesting ascent
        -- after the selected height has already been crossed. Start a bounded
        -- hover-speed descent target and clear the conflicting positive bias.
        desiredVs=-math.min(hoverSpeed,(-remainingTarget)/responseSeconds)
        self.outer.i=math.min(0,self.outer.i)
        outerLimited=true
    end
    if startupDemand and desiredVs>0 then
        -- Do not wind the climb-speed target to its nominal limit while the
        -- envelope is still filling against a grounded vessel. Allow only a
        -- small initial takeoff speed, then earn the larger command from
        -- sustained measured motion over the response horizon.
        local motionProgress=0
        if not s.launchLevelTarget and s.acquisitionMotionReadyAt then
            motionProgress=clamp((now-s.acquisitionMotionReadyAt)/
                systemsStartupSpeedRampHorizon(c,lag,state.sampleSeconds,s.lastAckWaitSeconds),0,1)
        end
        local initialSpeed=math.min(maxVs,math.max(c.hover_max_vertical_speed or 0.2,maxVs*0.05))
        local motionSpeedCap=initialSpeed+(maxVs-initialSpeed)*motionProgress
        if desiredVs>motionSpeedCap then
            desiredVs=motionSpeedCap;limiter="TAKEOFF RAMP"
            local integral=outerIntegralForDemand(self,desiredVs,remainingTarget,false)
            self.outer.i=integral and math.max(0,integral) or math.min(self.outer.i,oldOuterI)
            outerLimited=true
        end
    end
    if startupDemand and v.altitude<controlAltitude(s) then
        local safeSpeed=acquisitionBrakingSpeed(c,v,s,actualRatio,gravity,horizon,envelopeHorizon)
        if desiredVs>safeSpeed then
            desiredVs=safeSpeed;limiter="BRAKING"
            -- Back-calculate the altitude integral to the lag-limited speed
            -- command. Merely freezing it would preserve a saturated climb
            -- offset through a long fill delay and slow recovery after braking.
            self.outer.i=outerIntegralForDemand(self,desiredVs,remainingTarget,true) or
                math.min(self.outer.i,oldOuterI)
            outerLimited=true
        end
    end
    -- Startup speed grows with measured support. Shape both acceleration and
    -- braking with the same physical bound so a noisy forecast cannot drop a
    -- positive command to zero in one sample and restart the climb next tick.
    local requestedVs=desiredVs
    if startupDemand and requestedVs>0 then
        local unsupported=requestedVs
        requestedVs=math.min(requestedVs,maxVs*systemsSupportProgress(actualRatio,1))
        if requestedVs<unsupported-1e-9 then limiter="V/S DEMAND LIM" end
    end
    if startupDemand then
        local acceleration=systemsStartupAcceleration(c,lag,state.sampleSeconds,s.lastAckWaitSeconds)
        local slew=acceleration*commandSlewDt
        local previousVs=self.verticalTarget or 0
        local bounded=clamp(requestedVs,previousVs-slew,previousVs+slew)
        if math.abs(bounded-desiredVs)>1e-9 then
            desiredVs=bounded;limiter=bounded>previousVs and "ACCEL LIMIT" or "DECEL LIMIT"
            self.outer.i=outerIntegralForDemand(self,desiredVs,remainingTarget,false) or oldOuterI
            outerLimited=true
        end
    end
    s.speedLimiter=limiter
    self.verticalTarget=clamp(desiredVs,-maxVs,maxVs)
    self.speedLimited=outerLimited==true
    demand.oldInnerI=oldInnerI
    demand.leadVs=leadVs
    demand.lag=lag
    demand.horizon=horizon
    demand.hoverSpeed=hoverSpeed
    demand.remainingTarget=remainingTarget
    demand.holdApproachActive=holdApproachActive
    demand.captureApproach=captureApproach
end

-- Summary: Calculate vertical-speed feedback and gate startup integration on supply observations.
local function acquisitionSpeedEffort(self,io,s,demand)
    local c = demand.c
    local dt = demand.dt
    local startupDemand = demand.startupDemand
    local oldInnerI = demand.oldInnerI
    local leadVs = demand.leadVs
    local lag = demand.lag
    local speedError=self.verticalTarget-leadVs
    local effort,innerLimited=self.inner:step(self.verticalTarget,leadVs,dt,
        -(c.max_feed_fraction or 0.15),c.max_feed_fraction or 0.15)
    local state=s.dynamics or {}
    local supplySettled=state.supplyStable==true and state.responseRatesStable==true and
        state.outputsValid==true and state.efficienciesValid==true and
        state.knownLowEfficiency~=true and state.supplyStep~=true and
        -- After an airborne start or recovery no response lag is measured
        -- until a large lift step happens, which a steady HOLD never makes.
        -- Requiring it froze the speed integral (logged 2026-10-21: 11
        -- blocks below target at +0.01 b/s for minutes, integral pinned).
        -- HOLD already estimates the lag for its lead; takeoff still waits.
        (lag~=nil or (s.phase=="READY" and not startupDemand))
    local unwindingIntegral=oldInnerI*speedError<0
    -- READY hold: the gas supply changes continuously during every climb
    -- (more gas per block as pressure falls), so supply-stability gating froze
    -- the integral upward for whole climbs while letting it wind down freely
    -- in descents (logged 2026-10-22: integral flat at 6.1 for 60 s of a climb,
    -- -6 after a descent, 7.5 block undershoot). Takeoff keeps the gate.
    local holdIntegral=s.phase=="READY" and not startupDemand
    if not supplySettled and not holdIntegral and self.inner.i>oldInnerI and not unwindingIntegral then
        -- A cold/stepped boiler and unmeasured fill delay are not evidence
        -- that extra integral demand is safe. Opposing error can still unwind.
        self.inner.i=oldInnerI
        effort=clamp(self.inner.g.kp*speedError+self.inner.g.ki*self.inner.i+
            self.inner.g.kd*self.inner.d,-(c.max_feed_fraction or 0.15),c.max_feed_fraction or 0.15)
    end
    self.effort=effort;self.feedLimited=innerLimited==true
    s.acquisitionPidActive=true
    demand.effort=effort
    demand.innerLimited=innerLimited
    demand.speedError=speedError
end

-- Summary: Combine hover feedforward and speed effort within the existing support and acceleration bounds.
local function acquisitionSupportDemand(self,io,s,demand)
    local c = demand.c
    local v = demand.v
    local maxVs = demand.maxVs
    local responseSeconds = demand.responseSeconds
    local gravity = demand.gravity
    local startupDemand = demand.startupDemand
    local feedForward = demand.feedForward
    local oldInnerI = demand.oldInnerI
    local lag = demand.lag
    local horizon = demand.horizon
    local hoverSpeed = demand.hoverSpeed
    local holdApproachActive = demand.holdApproachActive
    local effort = demand.effort
    local speedError = demand.speedError
    local state=s.dynamics or {}
    local dragKnown=finite(state.verticalDragEstimate) and state.verticalDragEstimate>=0
    local drag=dragKnown and state.verticalDragEstimate or 0
    -- Account for signed vertical drag: it opposes ascent and helps brake a
    -- descent. The speed PID supplies the remaining support demand.
    -- Feed drag forward for the COMMANDED vertical speed, never more than the
    -- speed actually reached in that direction. Feeding it from measured
    -- speed was positive feedback: the drag estimate also absorbs hover-model
    -- error and runs high, so a faster climb asked for more lift and climbed
    -- faster (logged 2026-10-20: desired support 1.2 while commanded -5 b/s,
    -- runaway to +7 b/s, then the mirror image to -6 b/s). Bounded to 5% of
    -- weight; the speed PID supplies the rest.
    local commanded=finite(self.verticalTarget) and self.verticalTarget or 0
    local speedForDrag=commanded
    if commanded*v.verticalSpeed>0 and math.abs(v.verticalSpeed)<math.abs(commanded) then
        speedForDrag=v.verticalSpeed
    end
    local measuredResistance=dragKnown and drag*speedForDrag or 0
    local dragCompensation=finite(gravity) and gravity>0 and measuredResistance/gravity or 0
    -- The estimate runs high, so a 5% bound sat saturated through every
    -- commanded descent as a constant bias; keep it small.
    dragCompensation=clamp(dragCompensation,-0.02,0.02)
    -- READY hold uses no drag feed-forward: the estimate is unreliable and
    -- every way of switching the term caused a 2% lift step. The speed
    -- integral learns steady error instead. Startup keeps it.
    if not startupDemand then dragCompensation=0 end
    local supportBaseline=feedForward.targetSupportRatio+dragCompensation
    local holdBraking=not startupDemand and v.verticalSpeed*speedError<0
    s.holdFeedForwardLimited=false
    s.dragSupportCompensation=dragCompensation
    if holdBraking and dragCompensation*v.verticalSpeed>0 then
        -- While braking, drop the drag term only if it pushes in the
        -- direction of the motion being arrested. A term that already
        -- opposes the motion stays: removing a negative (descent) term the
        -- moment she drifted upward was a +2% lift step that restarted the
        -- climb (logged 2026-10-20 as gas jumps of ~1500 per chamber). Do NOT anchor the baseline
        -- to measured support: measured support lags the request by the ACK
        -- and fill delay, so "measured minus correction" ratcheted support
        -- down for the whole rise and up for the whole fall (logged
        -- 2026-10-20: ~25 s, +/-8 block cycle independent of PID gains).
        s.holdFeedForwardLimited=math.abs(dragCompensation)>1e-9
        supportBaseline=feedForward.targetSupportRatio
    end
    -- READY vertical drag feed-forward. Her vertical drag balances about
    -- 1.9% of weight per b/s (logged 2026-10-22: +1.5% above hover held
    -- +0.85 b/s, -2% held -1.0 b/s; time constant ~5.3 s, like horizontal).
    -- Without it the speed PID (0.012 per b/s of error) supplied only ~1.7%
    -- and climbs crept at 0.3-0.9 b/s against a 2.4 b/s command. Fed from the
    -- COMMANDED speed only (never measured speed: that was positive
    -- feedback), so it shrinks smoothly as the altitude loop closes in.
    if not startupDemand then
        local perBps=Registry.number(c,"altitude_control.vertical_drag_support_per_bps")
        local vsFeedForward=clamp(perBps*commanded,-(c.max_feed_fraction or 0.15),c.max_feed_fraction or 0.15)
        supportBaseline=supportBaseline+vsFeedForward
        s.verticalSpeedFeedForward=vsFeedForward
    end
    s.appliedDragSupportCompensation=supportBaseline-feedForward.targetSupportRatio
    local minimumSupport=math.max(0,1-c.lift_balance_tolerance_fraction)
    local maximumSupport=1+c.lift_balance_tolerance_fraction
    local uncappedSupportRequest=clamp(supportBaseline+effort,minimumSupport,maximumSupport)
    local desiredRatio=uncappedSupportRequest
    if (startupDemand or s.phase=="READY") and finite(gravity) and gravity>0 then
        -- Bound total support demand by the speed-loop acceleration request in
        -- both startup and the delayed-response HOLD handoff. HOLD uses its
        -- measured response horizon; only takeoff uses the deliberately slow
        -- startup speed ramp. Signed measured drag remains separate.
        local horizon=startupDemand and systemsStartupControlHorizon(c,lag,state.sampleSeconds) or
            math.max(finite(lag) and lag or 0,state.sampleSeconds or 0.5)
        local holdAccelerationHorizon=math.max(responseSeconds,
            finite(lag) and lag or 0,finite(state.sampleSeconds) and state.sampleSeconds or 0.5)
        local accelerationLimit
        if startupDemand then
            accelerationLimit=systemsStartupAcceleration(c,lag,state.sampleSeconds,s.lastAckWaitSeconds)
        else
            -- Preserve gentle normal HOLD corrections around the setpoint.
            -- Away from target, taper in measured-response authority in both
            -- directions. A distant ascent needs the same ability to leave
            -- hover as a distant descent; the gentle cap alone can settle at
            -- neutral support without producing the requested motion.
            local normalHoldAcceleration=maxVs/SYSTEMS_STARTUP_SPEED_RAMP_SECONDS
            accelerationLimit=normalHoldAcceleration
            local holdError=controlAltitude(s)-v.altitude
            local brakingClearance=math.max(3,hoverSpeed*responseSeconds)
            if self.verticalTarget~=0 then
                local direction=self.verticalTarget>0 and 1 or -1
                local responseAcceleration=maxVs/holdAccelerationHorizon
                local speed=math.abs(v.verticalSpeed)
                local stoppingRange=speed*holdAccelerationHorizon+
                    speed*speed/(2*math.max(responseAcceleration,0.01))
                local authorityRange=math.max(brakingClearance,stoppingRange,maxVs*responseSeconds,1)
                local altitudeAuthority=clamp((direction*holdError-brakingClearance)/authorityRange,0,1)
                local speedAuthority=direction<0 and clamp(-speedError/math.max(maxVs,0.01),0,1) or 0
                local authority=math.max(altitudeAuthority,speedAuthority)
                accelerationLimit=normalHoldAcceleration+
                    (responseAcceleration-normalHoldAcceleration)*authority
            end
        end
        local requestedAcceleration=speedError/math.max(horizon,0.5)
        if startupDemand and speedError<0 then
            -- Braking follows the measured actuator response, not the slower
            -- positive speed ramp. This matches the acceleration bound used
            -- by the stopping-distance governor while keeping deceleration
            -- proportional for small speed errors.
            local brakingHorizon=math.max(state.sampleSeconds or 0.5,
                finite(lag) and lag or 0.5)
            requestedAcceleration=speedError/brakingHorizon
        elseif startupDemand and not s.acquisitionMotionReadyAt and speedError>0 then
            -- A grounded vessel cannot earn its measured-motion proof when
            -- the speed-loop cap asks for less acceleration than unknown drag
            -- consumes. Use the bounded startup acceleration once to establish
            -- gentle motion; afterward the measured drag feed-forward and
            -- slower feedback horizon govern the ramp.
            requestedAcceleration=accelerationLimit
        end
        requestedAcceleration=clamp(requestedAcceleration,-accelerationLimit,accelerationLimit)
        s.lastRequestedAcceleration=requestedAcceleration
        local lowerEffort=math.min(0,requestedAcceleration)/gravity
        local upperEffort=math.max(0,requestedAcceleration)/gravity
        -- In HOLD, centre the acceleration band on the hover support the
        -- integral has learned, not on the model's 1.00. The model can be ~5%
        -- off at altitude; a band around 1.00 (with back-calculation) kept the
        -- integral from ever reaching the real hover point, so she could not
        -- descend (logged 2026-10-20: 30 blocks above target, -2 b/s asked).
        local learnedCentre=supportBaseline
        if not startupDemand then
            local g=self.inner.g
            local learned=finite(g.ki) and finite(self.inner.i) and g.ki*self.inner.i or 0
            learnedCentre=supportBaseline+clamp(learned,-(c.max_feed_fraction or 0.15),c.max_feed_fraction or 0.15)
        end
        desiredRatio=clamp(uncappedSupportRequest,
            clamp(learnedCentre+lowerEffort,minimumSupport,maximumSupport),
            clamp(learnedCentre+upperEffort,minimumSupport,maximumSupport))
        if (holdApproachActive or holdBraking) and v.verticalSpeed*speedError<0 and
            (uncappedSupportRequest-learnedCentre)*requestedAcceleration<=0 then
            -- Retain learned hover support. Only replace an integral that is
            -- opposing braking, using the existing gentle acceleration bound;
            -- the back-calculation below transfers it to that bounded effort.
            desiredRatio=clamp(learnedCentre+requestedAcceleration/gravity,minimumSupport,maximumSupport)
        end
        if math.abs(desiredRatio-uncappedSupportRequest)>1e-9 then
            local gains=self.inner.g
            if finite(gains.ki) and gains.ki>0 and finite(gains.kp) and finite(gains.kd) then
                local allowedEffort=desiredRatio-supportBaseline
                local limit=finite(gains.integral_limit) and math.max(0,gains.integral_limit) or 0
                local allowedIntegral=(allowedEffort-gains.kp*speedError-gains.kd*self.inner.d)/gains.ki
                -- When the band cut the request in the speed error's own direction (she
                -- needs to climb and was given less support, or to sink and was given
                -- more), a large proportional term puts allowedIntegral below the learned
                -- hover integral, and since the band is centred on that integral each such
                -- sample lowers the band again. The integral then ratchets away from hover
                -- against the error, as in the stalled selected-speed loop. In that case
                -- it may rise freely or fall back to the learned hover value (the seeded
                -- offset, else 0), but not below it, nor further below if already there.
                -- A cut against the error (braking) keeps the full back-calculation.
                local floor=finite(self.hoverOffsetSeeded) and self.hoverOffsetSeeded/gains.ki or 0
                if speedError>0 and desiredRatio<uncappedSupportRequest then
                    allowedIntegral=math.max(allowedIntegral,math.min(oldInnerI,floor))
                elseif speedError<0 and desiredRatio>uncappedSupportRequest then
                    allowedIntegral=math.min(allowedIntegral,math.max(oldInnerI,floor))
                end
                self.inner.i=clamp(allowedIntegral,-limit,limit)
                effort=clamp(gains.kp*speedError+gains.ki*self.inner.i+gains.kd*self.inner.d,
                    -(c.max_feed_fraction or 0.15),c.max_feed_fraction or 0.15)
                self.effort=effort;self.feedLimited=true
            else self.inner.i=oldInnerI end
        end
    end
    -- A settled envelope can be numerically at neutral support while the
    -- extremely small startup speed-loop margin never produces actual motion.
    -- Require sustained quiet motion and output caught up to every bulk target
    -- before renewing bounded acceleration. Never boost a still-filling plant.
    demand.state=state
    demand.supportBaseline=supportBaseline
    demand.holdBraking=holdBraking
    demand.minimumSupport=minimumSupport
    demand.maximumSupport=maximumSupport
    demand.desiredRatio=desiredRatio
    demand.effort=effort
end

-- Summary: Apply measured acquisition shortfall and retained hover-drift corrections, then finalize anti-windup.
local function acquisitionStallCorrection(self,io,s,demand)
    local c = demand.c
    local v = demand.v
    local dt = demand.dt
    local actualRatio = demand.actualRatio
    local now = demand.now
    local responseSeconds = demand.responseSeconds
    local gravity = demand.gravity
    local startupDemand = demand.startupDemand
    local oldInnerI = demand.oldInnerI
    local lag = demand.lag
    local hoverSpeed = demand.hoverSpeed
    local remainingTarget = demand.remainingTarget
    local holdApproachActive = demand.holdApproachActive
    local captureApproach = demand.captureApproach
    local effort = demand.effort
    local innerLimited = demand.innerLimited
    local speedError = demand.speedError
    local state = demand.state
    local supportBaseline = demand.supportBaseline
    local holdBraking = demand.holdBraking
    local minimumSupport = demand.minimumSupport
    local maximumSupport = demand.maximumSupport
    local desiredRatio = demand.desiredRatio
    local outputSettled=state.complete==true and state.outputsValid==true
    for _,q in ipairs(QUADS) do
        for name,provider in pairs(io.nodes[q].providers or {}) do
            if provider.controlRole=="bulk" then
                local target=s.currentTargets and s.currentTargets[q] and s.currentTargets[q][name]
                if not finite(target) or provider.gasOutputValid~=true or not finite(provider.gasOutput) or
                    math.abs(provider.gasOutput-target)>math.max(1,target*.0001) then outputSettled=false end
            end
        end
    end
    local quietShortfall=captureApproach and remainingTarget>SYSTEMS_TARGET_TOLERANCE_BLOCKS and
        self.verticalTarget>0 and math.abs(v.verticalSpeed)<=.02 and
        finite(state.verticalAccelerationRaw) and math.abs(state.verticalAccelerationRaw)<=.005 and
        outputSettled and state.supplyStep~=true
    s.acquisitionStallRecovery=false
    if quietShortfall then
        s.acquisitionStallSince=s.acquisitionStallSince or now
        local dwell=math.max(10,finite(lag) and lag or SYSTEMS_STARTUP_CONTROL_HORIZON_SECONDS)
        if now-s.acquisitionStallSince>=dwell then
            local acceleration=math.min(systemsStartupAcceleration(c,lag,state.sampleSeconds,s.lastAckWaitSeconds),
                hoverSpeed/responseSeconds)
            local recoveryDemand=clamp(actualRatio+acceleration/gravity,minimumSupport,maximumSupport)
            if recoveryDemand>desiredRatio then
                desiredRatio=recoveryDemand;s.acquisitionStallRecovery=true
                self.effort=desiredRatio-supportBaseline
            end
        end
    else s.acquisitionStallSince=nil end
    -- Climb stall recovery: lift estimates carry about 1% error, so a small
    -- commanded margin can leave the ship hovering far below its target.
    -- While well below target, commanded upward and not moving, raise the
    -- support request slowly until she climbs; release it once she does.
    local stallBoost=s.climbStallBoost or 0
    if startupDemand and remainingTarget>8 and self.verticalTarget>0 and finite(v.verticalSpeed) then
        if v.verticalSpeed<math.min(0.15,0.5*self.verticalTarget) and outputSettled and state.supplyStep~=true then
            -- Stalled or sinking while commanded up: the hover estimate is
            -- short. The measured shortfall at about Y 95 was ~0.6% of weight,
            -- so build the margin within seconds rather than minutes.
            s.climbStallSince=s.climbStallSince or now
            if now-s.climbStallSince>=4 then stallBoost=math.min(0.05,stallBoost+0.003*math.max(0,dt)) end
        elseif v.verticalSpeed>1.2*self.verticalTarget then
            -- Climbing faster than commanded: hand the margin back gradually.
            s.climbStallSince=nil
            stallBoost=math.max(0,stallBoost-0.002*math.max(0,dt))
        else
            -- Climbing slower than commanded. The support actually delivered
            -- trails the request by the ACK wait plus balloon fill (~0.6% of
            -- weight in logged climbs), as large as the whole startup
            -- acceleration budget, so she crept up at ~0.2 b/s with near-zero
            -- measured acceleration. Learn that shortfall: while measured
            -- acceleration stays below the requested acceleration, add the
            -- missing fraction of weight over an 8 s time constant.
            s.climbStallSince=nil
            local requested=s.lastRequestedAcceleration
            local measured=finite(state.verticalAcceleration) and state.verticalAcceleration or state.verticalAccelerationRaw
            if finite(requested) and requested>0 and finite(measured) and finite(gravity) and gravity>0 and
                outputSettled and state.supplyStep~=true and measured<requested then
                local missing=clamp((requested-measured)/gravity,0,0.01)
                stallBoost=math.min(0.05,stallBoost+missing/8*math.max(0,dt))
            end
        end
    elseif startupDemand and s.launchLevelTarget and s.launchAirborne and
        remainingTarget>Vertical.LAUNCH_LEVEL_TOLERANCE_BLOCKS and self.verticalTarget>0 and
        finite(v.verticalSpeed) and state.complete==true and state.outputsValid==true and
        state.supplyStable==true and state.supplyStep~=true then
        -- Small provider adjustments can keep the outputs from matching every ceiling
        -- while the hull is effectively stationary. Use the measured speed shortfall
        -- and stable supply to build a bounded margin before the capture band.
        if v.verticalSpeed<math.min(0.10,0.5*self.verticalTarget) then
            s.climbStallSince=s.climbStallSince or now
            if now-s.climbStallSince>=4 then
                stallBoost=math.max(stallBoost,math.min(0.01,stallBoost+0.001*math.max(0,dt)))
            end
        else
            s.climbStallSince=nil
            if v.verticalSpeed>=self.verticalTarget then
                stallBoost=math.max(0,stallBoost-0.004*math.max(0,dt))
            end
        end
    elseif s.phase=="READY" and finite(v.verticalSpeed) and finite(remainingTarget) then
        -- HOLD support bias. HOLD may only request ~0.2% of weight beyond the
        -- estimated hover support, smaller than that estimate's own error, so
        -- she could sink (or rise) slowly away from the target while the
        -- controller believed it was holding. While more than a block off
        -- target and drifting slowly (not moving toward it), learn a slow offset in the
        -- target's direction; keep it once she holds (it is the estimate's
        -- error), and unlearn it the same way after an overshoot.
        s.climbStallSince=nil
        -- Near-target braking takes precedence over a historical drift boost.
        -- The allocator still limits actual ceiling travel; retaining this
        -- offset here can reverse the requested braking acceleration's sign.
        if (holdApproachActive or holdBraking) and v.verticalSpeed*speedError<0 and stallBoost*speedError<0 then
            stallBoost=0;s.holdDriftSince=nil
        end
        local towardTarget=remainingTarget>0 and v.verticalSpeed or -v.verticalSpeed
        if math.abs(remainingTarget)>1 and towardTarget<0.05 and math.abs(v.verticalSpeed)<0.15 then
            s.holdDriftSince=s.holdDriftSince or now
            if now-s.holdDriftSince>=20 then
                local direction=remainingTarget>0 and 1 or -1
                -- Five times faster once the progress watchdog has declared an
                -- altitude stall: whatever is holding her, lean on it.
                local rate=self.altitudeProgressStalled and 0.001 or 0.0002
                stallBoost=clamp(stallBoost+direction*rate*math.max(0,dt),-0.03,0.05)
            end
        else
            s.holdDriftSince=nil
        end
    else
        -- Near the target or outside the climb: fade any margin out smoothly.
        s.climbStallSince=nil;stallBoost=math.max(0,stallBoost-0.004*math.max(0,dt))
    end
    s.climbStallBoost=stallBoost
    if stallBoost~=0 then
        desiredRatio=clamp(desiredRatio+stallBoost,minimumSupport,maximumSupport)
        if math.abs(stallBoost)>0.002 then
            s.speedLimiter=s.phase=="READY" and "HOLD SUPPORT BIAS" or "CLIMB STALL BOOST"
        end
    end
    if innerLimited and ((effort>=c.max_feed_fraction and speedError>0) or
        (effort<=-c.max_feed_fraction and speedError<0)) then self.inner.i=oldInnerI end
    s.lastDesiredRatio=desiredRatio
    return desiredRatio
end

-- Summary: Compute bounded vertical-speed and lift-ratio demand from altitude error and measured dynamics.
function Vertical:systemsAcquisitionControl(io,s,dt,actualRatio,now,slewDt,controls)
    local c=self.config;local v=io.vessel
    local state=s.dynamics or {}
    local startupDemand=s.phase=="MAIN_LIFT"
    -- Keep virtual speed-target slew bounded across an ACK wait. The startup
    -- acceleration itself has already been reduced by the measured command
    -- cadence, so this capped elapsed budget lets a braking target respond
    -- without feeding the entire wait into either PID integrator.
    local commandSlewDt=finite(slewDt) and slewDt>0 and
        math.min(slewDt,SYSTEMS_MAX_SLEW_CATCHUP_SECONDS) or dt
    local maxVs=startupDemand and systemsStartupNominalSpeed(c) or (c.max_vertical_speed or 1)
    local responseSeconds=math.max(c.hover_capture_seconds or 5,1)
    local gravity=math.abs(v.environment.gravity.y)
    local feedForward,feedReason=self:systemsHoverFeedForward(io,s,now)
    if not feedForward then
        if not startupDemand then
            s.acquisitionPidActive=false;s.feedForwardReason=feedReason
            return nil,feedReason or "HOLD PLANT INPUTS UNAVAILABLE"
        end
        -- Preserve the slow measured-lift ramp if output telemetry is absent,
        -- but do not claim a nested PID is active without its verified plant
        -- inputs. No integrator or trim state is changed on this fallback.
        s.acquisitionPidActive=false;s.feedForwardReason=feedReason
        s.speedLimiter="NO LIFT OUTPUT DATA"
        local desired=clamp((controlAltitude(s)-v.altitude)/responseSeconds,-maxVs,maxVs)
        if s.launchLevelTarget then desired=math.min(desired,math.max(c.hover_max_vertical_speed or 0.2,maxVs*0.05)) end
        local lag=s.responseLagSeconds
        local horizon=systemsStartupControlHorizon(c,lag,(s.dynamics or {}).sampleSeconds)
        if startupDemand and v.altitude<controlAltitude(s) then
            local envelopeHorizon=systemsStartupEnvelopeHorizon(lag,state.sampleSeconds)
            desired=math.min(desired,acquisitionBrakingSpeed(c,v,s,actualRatio,gravity,horizon,envelopeHorizon))
        end
        if desired>0 then
            desired=math.min(desired,maxVs*systemsSupportProgress(actualRatio,1))
            local acceleration=systemsStartupAcceleration(c,lag,state.sampleSeconds,s.lastAckWaitSeconds)
            desired=math.min(desired,(self.verticalTarget or 0)+acceleration*commandSlewDt)
        end
        self.verticalTarget=desired
        self.effort=0;self.feedLimited=false;self.speedLimited=false
        return clamp(1+(self.verticalTarget-v.verticalSpeed)/(gravity*responseSeconds),
            math.max(0,1-c.lift_balance_tolerance_fraction),1+c.lift_balance_tolerance_fraction)
    end
    s.feedForwardReason=nil
    local demand={
        c=c,
        v=v,
        dt=dt,
        actualRatio=actualRatio,
        now=now,
        commandSlewDt=commandSlewDt,
        maxVs=maxVs,
        responseSeconds=responseSeconds,
        gravity=gravity,
        startupDemand=startupDemand,
        feedForward=feedForward,
    }
    acquisitionVerticalDemand(self,io,s,demand,controls)
    acquisitionSpeedEffort(self,io,s,demand)
    acquisitionSupportDemand(self,io,s,demand)
    return acquisitionStallCorrection(self,io,s,demand)
end

Vertical.startupLookaheadSeconds=startupLookaheadSeconds

Vertical.systemsStartupNominalSpeed=systemsStartupNominalSpeed

Vertical.systemsStartupSpeedLimit=systemsStartupSpeedLimit

Vertical.systemsStartupAcceleration=systemsStartupAcceleration

return Vertical
