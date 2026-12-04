-- Section: Lift dynamics | Measured support, vertical drag and response lag.
local finite=require("avionics.mathx").finite
local LiftModel=require("avionics.flight.lift_model")
local airPressure=LiftModel.airPressure
local steamCount=LiftModel.steamCount
local Dynamics={}
local QUADS={"FL","FR","BL","BR"}
Dynamics.SYSTEMS_FULL_BOILER_EFFICIENCY=0.95
local SYSTEMS_FULL_BOILER_EFFICIENCY=Dynamics.SYSTEMS_FULL_BOILER_EFFICIENCY
Dynamics.SYSTEMS_LIFT_PROGRESS_EPSILON=0.005
local SYSTEMS_LIFT_PROGRESS_EPSILON=Dynamics.SYSTEMS_LIFT_PROGRESS_EPSILON
local SYSTEMS_LIFT_RESPONSE_ONSET_EPSILON=0.0001
local SYSTEMS_RATE_STABLE_SAMPLES=3

-- Summary: Track support, climb, supply stability and onset lag from successive samples.
function Dynamics.observe(io,s,now)
    local v=io.vessel
    local pressure=airPressure(v)
    if not pressure or not finite(v.mass) or v.mass<=0 then return end
    local totalLift=0
    local current={at=now,quadrants={},outputsValid=true,efficienciesValid=true,
        fullEfficiency=true,knownLowEfficiency=false,complete=true}
    for _,q in ipairs(QUADS) do
        local node=io.nodes[q];local balloon=node and node.balloon or {}
        local item={}
        if balloon.liftValid==true and finite(balloon.lift) then
            item.lift=balloon.lift;totalLift=totalLift+balloon.lift
        end
        if balloon.filledVolumeValid==true and balloon.capacityValid==true and
            finite(balloon.filledVolume) and finite(balloon.capacity) and balloon.capacity>0 and
            balloon.filledVolume>=0 and balloon.filledVolume<=balloon.capacity then
            item.filledVolume=balloon.filledVolume;item.capacity=balloon.capacity
            item.fillFraction=balloon.filledVolume/balloon.capacity
        end
        local output,outputCount,efficiency,efficiencyCount=0,0,0,0
        local minimumEfficiency
        for _,provider in pairs(node and node.providers or {}) do
            if provider.controlRole=="bulk" then
                if provider.gasOutputValid==true and finite(provider.gasOutput) and provider.gasOutput>=0 then
                    output=output+provider.gasOutput;outputCount=outputCount+1
                end
                if provider.boilerEfficiencyValid==true and finite(provider.boilerEfficiency) and
                    provider.boilerEfficiency>=0 then
                    efficiency=efficiency+provider.boilerEfficiency;efficiencyCount=efficiencyCount+1
                    minimumEfficiency=minimumEfficiency and math.min(minimumEfficiency,provider.boilerEfficiency) or
                        provider.boilerEfficiency
                end
            end
        end
        if outputCount==steamCount(node) then item.gasOutput=output else current.outputsValid=false end
        if efficiencyCount==steamCount(node) then
            item.boilerEfficiency=efficiency/efficiencyCount
            item.minimumBoilerEfficiency=minimumEfficiency
            if minimumEfficiency<SYSTEMS_FULL_BOILER_EFFICIENCY then
                current.fullEfficiency=false;current.knownLowEfficiency=true
            end
        else current.efficienciesValid=false;current.fullEfficiency=false end
        if not item.filledVolume or not item.lift then current.complete=false end
        current.quadrants[q]=item
    end
    current.actualRatio=totalLift*pressure/v.mass
    current.verticalSpeed=v.verticalSpeed
    local previous=s.dynamics
    local sampleSeconds=(io.config.network and io.config.network.sample_interval_seconds) or 0.5
    if previous and now>previous.at then
        local dt=now-previous.at
        current.sampleSeconds=dt
        current.liftRate=(current.actualRatio-previous.actualRatio)/dt
        local liftRateHorizon=finite(s.responseLagSeconds) and
            math.max(s.responseLagSeconds,sampleSeconds) or sampleSeconds
        local liftRateAlpha=dt/(liftRateHorizon+dt)
        local previousLiftRate=finite(previous.projectedLiftRate) and
            previous.projectedLiftRate or current.liftRate
        current.projectedLiftRate=previousLiftRate+liftRateAlpha*(current.liftRate-previousLiftRate)
        local measuredAcceleration=(v.verticalSpeed-previous.verticalSpeed)/dt
        current.verticalAccelerationRaw=measuredAcceleration
        local priorAcceleration=finite(previous.verticalAcceleration) and previous.verticalAcceleration or measuredAcceleration
        local accelerationFilterSeconds=math.max(2,4*sampleSeconds)
        local accelerationAlpha=dt/(accelerationFilterSeconds+dt)
        current.verticalAcceleration=priorAcceleration+accelerationAlpha*(measuredAcceleration-priorAcceleration)
        local meanSpeed=(v.verticalSpeed+previous.verticalSpeed)*0.5
        local gravity=v.environment and v.environment.gravity and math.abs(v.environment.gravity.y)
        local meanRatio=(current.actualRatio+previous.actualRatio)*0.5
        local minimumDragSpeed=0.02
        if s.phase=="MAIN_LIFT" and finite(s.startAltitude) and finite(v.altitude) and
            v.altitude>s.startAltitude+0.1 then s.launchMotionVerified=true end
        local groundedStartup=s.phase=="MAIN_LIFT" and finite(s.startAltitude) and not s.launchMotionVerified
        current.groundedStartup=groundedStartup
        if groundedStartup then
            -- Ground contact supplies an unknown force. Dividing that force
            -- residual by a tiny vibration velocity invents enormous drag.
            -- Use the reported environment value until actual CoM ascent
            -- demonstrates free motion; also discard any earlier bad fit.
            local environmentDrag=v.environment and v.environment.universalDrag
            current.verticalDragEstimate=finite(environmentDrag) and environmentDrag>=0 and environmentDrag or 0
            current.verticalDragCandidate=nil;current.verticalDragSamples=0
            current.lowSpeedDragCandidate=nil;current.lowSpeedDragSamples=0
        elseif finite(gravity) and gravity>0 and finite(meanSpeed) and
            math.abs(meanSpeed)>minimumDragSpeed and finite(meanRatio) then
            local dragSample=(gravity*(meanRatio-1)-measuredAcceleration)/meanSpeed
            if finite(dragSample) and dragSample>0 then
                local lowSpeedDrag=math.abs(meanSpeed)<=0.05 and finite(previous.verticalDragEstimate)
                if lowSpeedDrag then
                    -- A low-speed sample can repair a biased initial estimate,
                    -- but do not divide noisy near-zero motion into an
                    -- unbounded drag jump. Require three mutually consistent
                    -- finite readings that also remain within a bounded step
                    -- of the established estimate.
                    local estimate=previous.verticalDragEstimate
                    local withinEstimate=math.abs(dragSample-estimate)<=math.max(estimate*0.5,0.25)
                    local priorCandidate=withinEstimate and previous.lowSpeedDragCandidate or nil
                    local consistent=priorCandidate and
                        math.abs(dragSample-priorCandidate)<=math.max(math.abs(priorCandidate)*0.25,0.02)
                    current.lowSpeedDragSamples=withinEstimate and consistent and
                        (previous.lowSpeedDragSamples or 0)+1 or (withinEstimate and 1 or 0)
                    current.lowSpeedDragCandidate=withinEstimate and (consistent and
                        (priorCandidate+dragSample)*0.5 or dragSample) or nil
                    current.verticalDragEstimate=estimate
                    if current.lowSpeedDragSamples>=3 then
                        local dragAlpha=dt/(math.max(3*sampleSeconds,4)+dt)
                        current.verticalDragEstimate=estimate+
                            (current.lowSpeedDragCandidate-estimate)*dragAlpha
                    end
                elseif finite(previous.verticalDragEstimate) then
                    current.lowSpeedDragCandidate=nil;current.lowSpeedDragSamples=0
                    local dragFilterSeconds=math.max(3*sampleSeconds,4)
                    local dragAlpha=dt/(dragFilterSeconds+dt)
                    current.verticalDragEstimate=previous.verticalDragEstimate+
                        (dragSample-previous.verticalDragEstimate)*dragAlpha
                else
                    -- Infer low-speed resistance only after three consistent
                    -- moving samples; this avoids dividing a single noisy
                    -- acceleration residual by a near-zero velocity.
                    local priorCandidate=previous.verticalDragCandidate
                    local consistent=finite(priorCandidate) and
                        math.abs(dragSample-priorCandidate)<=math.max(math.abs(priorCandidate)*0.25,0.02)
                    current.verticalDragSamples=consistent and (previous.verticalDragSamples or 0)+1 or 1
                    current.verticalDragCandidate=consistent and
                        (priorCandidate+dragSample)*0.5 or dragSample
                    if current.verticalDragSamples>=3 then
                        current.verticalDragEstimate=current.verticalDragCandidate
                    end
                end
            else
                current.verticalDragEstimate=previous.verticalDragEstimate
                current.verticalDragCandidate=nil;current.verticalDragSamples=0
            end
        else
            current.verticalDragEstimate=previous.verticalDragEstimate
            current.verticalDragCandidate=previous.verticalDragCandidate
            current.verticalDragSamples=previous.verticalDragSamples
        end
        local supplyStable=previous.outputsValid and current.outputsValid and
            previous.efficienciesValid and current.efficienciesValid
        local responseRatesStable=true
        local supplyStep=false
        for _,q in ipairs(QUADS) do
            local before,after=previous.quadrants[q],current.quadrants[q]
            -- Fill rate remains available even when output/efficiency telemetry
            -- is missing; those fields gate supply stability, not volume motion.
            if before and after and before.filledVolume and after.filledVolume then
                after.fillRate=(after.filledVolume-before.filledVolume)/dt
            end
            if not before or not after or before.gasOutput==nil or after.gasOutput==nil or
                before.boilerEfficiency==nil or after.boilerEfficiency==nil then
                supplyStable=false
            else
                local outputJump=before.gasOutput>0 and after.gasOutput>before.gasOutput*1.5
                local efficiencyJump=before.boilerEfficiency>0 and
                    after.boilerEfficiency>before.boilerEfficiency*1.5 and
                    after.boilerEfficiency-before.boilerEfficiency>0.05
                if outputJump or efficiencyJump then supplyStep=true end
                local outputChange=math.abs(after.gasOutput-before.gasOutput)
                local efficiencyChange=math.abs(after.boilerEfficiency-before.boilerEfficiency)
                if outputChange>math.max(math.abs(before.gasOutput)*0.1,0.001) or efficiencyChange>0.05 then
                    supplyStable=false
                end
                if before.filledVolume and after.filledVolume and before.capacity and after.capacity then
                    local oldRate=(before.fillRate or 0)
                    local newRate=after.fillRate
                    local fillRateTolerance=math.max(0.01,math.abs(oldRate)*0.2)
                    if math.abs(newRate-oldRate)>fillRateTolerance then responseRatesStable=false end
                else responseRatesStable=false end
            end
            if previous.quadrants[q] and current.quadrants[q] and
                previous.quadrants[q].lift and current.quadrants[q].lift then
                local oldRate=previous.quadrants[q].liftRate or 0
                local newRate=(current.quadrants[q].lift-previous.quadrants[q].lift)/dt
                current.quadrants[q].liftRate=newRate
                if math.abs(newRate-oldRate)>math.max(SYSTEMS_LIFT_PROGRESS_EPSILON,math.abs(oldRate)*0.2) then
                    responseRatesStable=false
                end
            else responseRatesStable=false end
        end
        if supplyStep then s.supplyStableSamples=0;s.supplyStepAt=now
        elseif supplyStable then s.supplyStableSamples=(s.supplyStableSamples or 0)+1
        else s.supplyStableSamples=0 end
        current.supplyStep=supplyStep
        current.supplyStable=(s.supplyStableSamples or 0)>=SYSTEMS_RATE_STABLE_SAMPLES
        current.responseRatesStable=responseRatesStable
        if supplyStep and s.responseProbe and s.responseProbe.excitation==true and current.fullEfficiency then
            -- A sudden source restoration is a new excitation. Restart the
            -- response measurement here so outage/recovery time is not folded
            -- into the normal envelope-fill lag.
            s.responseProbe={excitation=true,at=now,actualRatio=current.actualRatio,
                quadrants=clone(current.quadrants),ceilingSum=s.responseProbe.ceilingSum,
                liftRiseSamples=0,fillRiseSamples=0}
        end
        if s.responseProbe and s.responseProbe.excitation==true and current.fullEfficiency and current.outputsValid then
            local probe=s.responseProbe
            if not s.fillResponseLagSeconds then
                for _,q in ipairs(QUADS) do
                    local start=probe.quadrants[q];local after=current.quadrants[q]
                    if start and after and start.filledVolume and after.filledVolume and
                        finite(after.gasOutput) and after.gasOutput>0 and
                        math.abs(after.filledVolume-start.filledVolume)>1 then
                        if after.filledVolume<start.filledVolume then
                            start.filledVolume=after.filledVolume
                            probe.fillRiseSamples=0
                        else
                            start.filledVolume=after.filledVolume
                            probe.fillRiseSamples=(probe.fillRiseSamples or 0)+1
                            if probe.fillRiseSamples>=3 then
                                s.fillResponseLagSeconds=now-probe.at;break
                            end
                        end
                    end
                end
            end
            local positiveOutput=false
            for _,q in ipairs(QUADS) do
                local quadrant=current.quadrants[q]
                if quadrant and finite(quadrant.gasOutput) and quadrant.gasOutput>0 then positiveOutput=true;break end
            end
            if not s.liftResponseLagSeconds and positiveOutput then
                local change=current.actualRatio-probe.actualRatio
                if change< -SYSTEMS_LIFT_RESPONSE_ONSET_EPSILON then
                    -- START SYSTEMS can begin with residual lift from the
                    -- probe phase. Follow its measured decay so we do not
                    -- mistake the later return to that stale high level for
                    -- the beginning of an upward response.
                    probe.actualRatio=current.actualRatio
                    probe.liftRiseSamples=0
                elseif change>SYSTEMS_LIFT_RESPONSE_ONSET_EPSILON then
                    probe.actualRatio=current.actualRatio
                    probe.liftRiseSamples=(probe.liftRiseSamples or 0)+1
                    if probe.liftRiseSamples>=3 then
                        s.liftResponseLagSeconds=now-probe.at
                    end
                else
                    probe.liftRiseSamples=0
                end
            end
            if s.liftResponseLagSeconds then
                s.responseLagSeconds=math.max(s.liftResponseLagSeconds,s.fillResponseLagSeconds or 0,sampleSeconds)
                s.responseProbe=nil
            end
        end
    else
        current.supplyStable=false
        current.responseRatesStable=false
        s.supplyStableSamples=0
    end
    s.dynamics=current
end

return Dynamics
