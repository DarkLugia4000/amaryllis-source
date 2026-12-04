-- Section: Leveling | Chamber measurements, trim controllers and bulk allocation.
local Mathx=require("avionics.mathx")
local PID=require("avionics.pid")
local configuredProviderStrength=require("avionics.flight.lift_model").providerStrength
local finite,clamp=Mathx.finite,Mathx.clamp
local Leveling={manualMinimum=-2,manualMaximum=2}
local MANUAL_TRIM_MIN,MANUAL_TRIM_MAX=Leveling.manualMinimum,Leveling.manualMaximum
local QUADS={"FL","FR","BL","BR"}

-- Summary: Create leveling state with the live altitude-control configuration.
function Leveling.new(config)
    return setmetatable({config=config},{__index=Leveling})
end

-- Section: Leveling | Chamber-height feedback and retained trim allocation.
-- Summary: Reset trim PID state and optionally retain the coarse trim allocation.
function Leveling:resetTrim(preserveCoarse)
    local c=self.config
    local g={kp=c.trim_ceiling_per_block,ki=c.trim_pid.ki,kd=c.trim_pid.kd,
        integral_limit=c.trim_pid.integral_limit,derivative_filter_seconds=c.trim_pid.derivative_filter_seconds}
    self.rollTrim=PID.new(g);self.pitchTrim=PID.new(g)
    self.trim={FL=0,FR=0,BL=0,BR=0};self.trimStatus=nil;self.levelRates=nil
    if not preserveCoarse then
        self.coarseSteamTrim={roll=0,pitch=0}
        self.coarseSteamTrimIntegral={roll=0,pitch=0}
        self.coarseSteamTrimEngaged={roll=false,pitch=false}
    end
end

-- Height differences are in world blocks, not angles. Symmetric axis mixing
-- avoids learning four unrelated integrals and distinguishes roll from pitch.
-- The altitude PID absorbs any common lift added by clipping at probe floors.
-- Summary: Check that chamber observations are aligned closely enough for trim calculations.
function Leveling:coarseTrimSamplesAligned(io,now)
    local oldest,latest
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        local at=node and node.lastSeen
        if not finite(at) then return false,"STEAM TRIM SENSOR TIME UNAVAILABLE" end
        if type(io.nodeFresh)=="function" and finite(now) and not io:nodeFresh(q,now) then
            return false,"STEAM TRIM SENSOR STALE"
        end
        oldest=not oldest and at or math.min(oldest,at)
        latest=not latest and at or math.max(latest,at)
    end
    local sample=io.config and io.config.network and io.config.network.sample_interval_seconds or 0.5
    local maxSkew=math.max(1,finite(sample) and sample*2 or 1)
    if latest-oldest>maxSkew then return false,"STEAM TRIM SENSOR SKEW" end
    return true
end

-- Summary: Measure trim axes in world blocks from the four chamber sensors.
-- Returns raw heights/attitude, bounded manual bias and deadbanded PID inputs.
-- Missing heights return nil and retain controller state.
function Leveling.measureAxes(io,config)
    local heights={}
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        heights[q]=node and node.altitude and node.altitude.sensorWorldY
        if not finite(heights[q]) then return nil,"SECTION ALTITUDE UNAVAILABLE" end
    end
    local roll=(heights.FL+heights.BL-heights.FR-heights.BR)/4
    local pitch=(heights.FL+heights.FR-heights.BL-heights.BR)/4
    local bias=finite(config.manual_fore_aft_trim_blocks) and
        clamp(config.manual_fore_aft_trim_blocks,MANUAL_TRIM_MIN,MANUAL_TRIM_MAX) or 0
    -- The PID axis uses half the fore/aft mean-height difference.
    local target=bias/2
    local pitchDeadband=config.trim_deadband_blocks
    if bias~=0 then pitchDeadband=math.min(pitchDeadband,math.abs(target)*0.5) end
    return {heights=heights,roll=roll,pitch=pitch,manualBias=bias,pitchTarget=target,
        rollInput=math.abs(roll)<config.trim_deadband_blocks and 0 or roll,
        pitchInput=math.abs(target-pitch)<pitchDeadband and target or pitch}
end

-- Summary: Compute bounded roll and pitch corrections from chamber heights and the selected trim bias.
function Leveling:updateTrim(io,baseline,dt,slewDt,now,run)
    if not self.rollTrim then self:resetTrim() end
    -- While still resting on the ground, the measured tilt is the terrain
    -- and landing gear, not a lift imbalance. Leveling against it loads one
    -- end with extra lift that flips the ship the moment it lifts off.
    -- Until 1 block above the start height, hold the learned split.
    if run and not run.airborne then
        local v=io.vessel
        if v and finite(v.altitude) then
            run.groundAltitude=run.groundAltitude or v.altitude
            local ratio=run.dynamics and run.dynamics.actualRatio
            -- Lift carrying nearly all the weight also means the ground no
            -- longer holds the hull's attitude.
            if v.altitude>=run.groundAltitude+1 or (finite(ratio) and ratio>=0.97) then
                run.airborne=true;self.levelRates=nil
            end
        end
        if not run.airborne then
            local trim=self.coarseSteamTrim or {roll=0,pitch=0}
            self.trimStatus={active=true,grounded=true,reason="ON GROUND: HOLDING LEARNED LEVEL SPLIT",
                fineAuthorityLimited=false,authorityLimited=false,levelIndicated=false,
                coarseSteamTrimRoll=trim.roll,coarseSteamTrimPitch=trim.pitch,
                coarseSteamTrimActive=false,coarseSteamTrimLimited=false,
                rollIntegral=self.rollTrim.i,pitchIntegral=self.pitchTrim.i}
            return true
        end
    end
    local c=self.config
    local axes,axesReason=Leveling.measureAxes(io,c)
    if not axes then return nil,axesReason end
    local y,manualBias=axes.heights,axes.manualBias
    local roll,measuredRoll,measuredPitch=axes.rollInput,axes.roll,axes.pitch
    local pitchTarget=axes.pitchTarget
    local leveledHeights={FL=y.FL-manualBias/2,FR=y.FR-manualBias/2,
        BL=y.BL+manualBias/2,BR=y.BR+manualBias/2}
    local lowest,highest
    for _,q in ipairs(QUADS) do
        lowest=not lowest and leveledHeights[q] or math.min(lowest,leveledHeights[q])
        highest=not highest and leveledHeights[q] or math.max(highest,leveledHeights[q])
    end
    local levelSpread=highest-lowest
    local levelTolerance=0.5
    local pitchControlMeasurement=axes.pitchInput
    local oldRoll,oldPitch=self.rollTrim.i,self.pitchTrim.i
    local g=self.rollTrim.g;g.kp=c.trim_ceiling_per_block
    for key,value in pairs(c.trim_pid) do g[key]=value end
    local r,rs=self.rollTrim:step(0,roll,dt,-c.max_trim_ceiling_change,c.max_trim_ceiling_change)
    local pitchError=pitchTarget-pitchControlMeasurement
    local p,ps=self.pitchTrim:step(pitchTarget,pitchControlMeasurement,dt,
        -c.max_trim_ceiling_change,c.max_trim_ceiling_change)
    local rollSign={FL=1,FR=-1,BL=1,BR=-1}
    local pitchSign={FL=1,FR=1,BL=-1,BR=-1}
    -- PID rejects an integral increment before it crosses the output cap;
    -- that can leave output one increment below the limit. Still report the
    -- exhausted authority when the next outward increment cannot fit.
    local cap=c.max_trim_ceiling_change
    local nextR=r-g.ki*roll*dt;local nextP=p+g.ki*pitchError*dt
    local limited=rs or ps or (roll<0 and nextR>cap) or (roll>0 and nextR< -cap) or
        (pitchError>0 and nextP>cap) or (pitchError<0 and nextP< -cap)
    local freezeRoll,freezePitch=false,false
    for _,q in ipairs(QUADS) do
        local lo,hi=-c.max_trim_ceiling_change,c.max_trim_ceiling_change
        for name,provider in pairs(io.nodes[q].providers) do
            if provider.controlRole=="fine" then
                lo=math.max(lo,-baseline[q][name])
                hi=math.min(hi,provider.maxTarget-baseline[q][name])
            end
        end
        local raw=r*rollSign[q]+p*pitchSign[q]
        local wanted=clamp(raw,lo,hi)
        -- A high-side burner at its probe floor need not freeze learning on
        -- the low side: positive headroom can still correct the same moment.
        -- Stop axis integration when its requested positive lift is clipped.
        if raw>hi then
            limited=true
            if -roll*rollSign[q]>0 then freezeRoll=true end
            if pitchError*pitchSign[q]>0 then freezePitch=true end
        end
        -- Clipping the high side at zero must not prevent positive correction
        -- on the low side. Bulk altitude control absorbs the common lift.
        local step=c.trim_slew_ceiling_per_second*dt
        local previous=self.trim[q] or 0
        self.trim[q]=previous+clamp(wanted-previous,-step,step)
        if wanted>self.trim[q] then
            if -roll*rollSign[q]>0 then freezeRoll=true end
            if pitchError*pitchSign[q]>0 then freezePitch=true end
        end
        if wanted<self.trim[q] then
            if -roll*rollSign[q]<0 then freezeRoll=true end
            if pitchError*pitchSign[q]<0 then freezePitch=true end
        end
    end
    if freezeRoll and -roll*oldRoll>=0 then self.rollTrim.i=oldRoll end
    if freezePitch and pitchError*oldPitch>=0 then self.pitchTrim.i=oldPitch end
    local coarse={roll=0,pitch=0}
    local perBlock=finite(c.trim_ceiling_per_block) and math.max(0,c.trim_ceiling_per_block) or 0
    local fineBlocks=perBlock>0 and c.max_trim_ceiling_change/perBlock or math.huge
    local trimRate=finite(c.trim_slew_ceiling_per_second) and math.max(0,c.trim_slew_ceiling_per_second) or 0
    local coarseSeconds=finite(slewDt) and slewDt>0 and slewDt or dt
    coarseSeconds=math.min(coarseSeconds,3)
    local coarseFresh,coarseFreshReason=self:coarseTrimSamplesAligned(io,now)
    -- During MAIN_LIFT the chambers fill unevenly and the trim burner's
    -- small authority is irrelevant, so steam (bulk vent) leveling responds
    -- from the deadband and its gain and slew are multiplied by
    -- climb_trim_boost. HOLDING keeps the original gentle behaviour.
    local climbing=run~=nil and run.phase=="MAIN_LIFT"
    local climbBoost=climbing and finite(c.climb_trim_boost) and clamp(c.climb_trim_boost,1,20) or 1
    -- Large-tilt boost: beyond level_boost_start_blocks of tilt, steam leveling
    -- (slew, learned transfer, proportional cap and damping) scales with the
    -- tilt, up to level_boost_max, per axis. The look-ahead damping scales
    -- with it, as the MAIN_LIFT boost does.
    local boostStart=finite(c.level_boost_start_blocks) and c.level_boost_start_blocks>0 and c.level_boost_start_blocks or 0.5
    local boostMax=finite(c.level_boost_max) and clamp(c.level_boost_max,1,20) or 10
    local function axisBoost(tilt)
        local tiltBoost=math.abs(tilt)>boostStart and clamp(math.abs(tilt)/boostStart,1,boostMax) or 1
        return math.max(climbBoost,tiltBoost)
    end
    local rollBoost=axisBoost(measuredRoll)
    local pitchBoost=axisBoost(pitchTarget-measuredPitch)
    -- A tilt held beyond the boost start for two minutes is reported once leveling has had time to act.
    local largestTilt=math.max(math.abs(measuredRoll),math.abs(pitchTarget-measuredPitch))
    if run and run.phase=="READY" and largestTilt>boostStart then
        self.levelTiltSince=self.levelTiltSince or now
    else self.levelTiltSince=nil end
    local levelingWarning=self.levelTiltSince and finite(now) and now-self.levelTiltSince>=120 and
        "TILT UNCORRECTED 2 MIN: CHECK LOAD OR RESET LEVELING" or nil
    local coarseThreshold=climbBoost>1 and c.trim_deadband_blocks or fineBlocks
    -- Steam lift answers a vent change only after the envelope fills, so
    -- correcting the present tilt overshoots: the ship swings past level
    -- and the correction chases it (pitch-up, nosedive, repeat). Act on the
    -- tilt predicted one envelope response time ahead instead; this damps
    -- the swing and releases the correction while still tilted but recovering.
    -- Rates use the real time between samples; the PID dt can be shorter
    -- than the actual gap when commands wait on slow chamber ACKs.
    local rates=self.levelRates
    local elapsed=rates and finite(now) and finite(rates.at) and now-rates.at or nil
    if not rates or not elapsed or elapsed<0 or elapsed>15 then
        rates={roll=0,pitch=0,lastRoll=measuredRoll,lastPitch=measuredPitch,at=now};self.levelRates=rates
    elseif elapsed>0 then
        local filter=finite(c.trim_pid.derivative_filter_seconds) and c.trim_pid.derivative_filter_seconds or 2
        local alpha=elapsed/(filter+elapsed)
        rates.roll=rates.roll+alpha*((measuredRoll-rates.lastRoll)/elapsed-rates.roll)
        rates.pitch=rates.pitch+alpha*((measuredPitch-rates.lastPitch)/elapsed-rates.pitch)
        rates.lastRoll,rates.lastPitch,rates.at=measuredRoll,measuredPitch,now
    end
    local responseLag=run and run.responseLagSeconds
    local lead=clamp(finite(c.level_lead_seconds) and c.level_lead_seconds>0 and c.level_lead_seconds or
        (finite(responseLag) and responseLag or 5),1,30)
    local predictedRoll=measuredRoll+rates.roll*lead
    local predictedPitchError=(pitchTarget-measuredPitch)-rates.pitch*lead
    -- Use the prediction only to back off: never more correction than the
    -- present tilt asks for, less as the ship swings back, none once the
    -- predicted tilt has crossed level.
    local function damped(present,predicted)
        if present*predicted<=0 then return 0 end
        return (present>0 and 1 or -1)*math.min(math.abs(present),math.abs(predicted))
    end
    local dampedRoll=damped(measuredRoll,predictedRoll)
    local dampedPitchError=damped(pitchTarget-measuredPitch,predictedPitchError)
    local coarseIntegral=self.coarseSteamTrimIntegral or {roll=0,pitch=0}
    self.coarseSteamTrimIntegral=coarseIntegral
    local coarseEngaged=self.coarseSteamTrimEngaged or {roll=false,pitch=false}
    self.coarseSteamTrimEngaged=coarseEngaged
    local coarseLimit=0
    for _,q in ipairs(QUADS) do
        for _,provider in pairs(io.nodes[q].providers or {}) do
            if provider.controlRole=="bulk" and provider.gasType=="steam" and finite(provider.maxTarget) then
                coarseLimit=math.max(coarseLimit,provider.maxTarget-(provider.minimumNonzeroTarget or 0))
            end
        end
    end
    if coarseFresh and perBlock>0 and trimRate>0 then
        -- A slow bias transfer keeps a persistent weight imbalance from
        -- forcing the fine burners to hold a large steady offset. Coarse
        -- transfer follows the fine-control deadband, so it keeps learning
        -- toward zero inside the wider public level-acceptance tolerance.
        -- The resulting target still passes through the configured coarse
        -- output slew below, so learning can use half that rate without a
        -- per-batch lift discontinuity.
        -- A slower envelope gets a proportionally slower learned transfer;
        -- learning faster than the lift can respond is what winds up the swing.
        local transferBase=trimRate*0.5*clamp(5/lead,0.15,1)
        local rollTransfer,pitchTransfer=transferBase*rollBoost,transferBase*pitchBoost
        local rollDirection=measuredRoll>0 and -1 or (measuredRoll<0 and 1 or 0)
        if math.abs(measuredRoll)>c.trim_deadband_blocks and (rollBoost>1 or rs or math.abs(r)>=cap*0.8) then
            coarseEngaged.roll=true
        end
        if rollDirection~=0 and coarseIntegral.roll*rollDirection<0 then
            coarseIntegral.roll=coarseIntegral.roll+clamp(-coarseIntegral.roll,
                -rollTransfer*coarseSeconds,rollTransfer*coarseSeconds)
        elseif coarseEngaged.roll and math.abs(measuredRoll)>c.trim_deadband_blocks then
            coarseIntegral.roll=clamp(coarseIntegral.roll+rollDirection*rollTransfer*coarseSeconds,
                -coarseLimit,coarseLimit)
        end
        local rawPitchError=pitchTarget-measuredPitch
        local pitchDirection=rawPitchError>0 and 1 or (rawPitchError<0 and -1 or 0)
        if math.abs(rawPitchError)>c.trim_deadband_blocks and (pitchBoost>1 or ps or math.abs(p)>=cap*0.8) then
            coarseEngaged.pitch=true
        end
        if pitchDirection~=0 and coarseIntegral.pitch*pitchDirection<0 then
            coarseIntegral.pitch=coarseIntegral.pitch+clamp(-coarseIntegral.pitch,
                -trimRate*pitchBoost*coarseSeconds,trimRate*pitchBoost*coarseSeconds)
        elseif coarseEngaged.pitch and math.abs(rawPitchError)>c.trim_deadband_blocks then
            coarseIntegral.pitch=clamp(coarseIntegral.pitch+pitchDirection*pitchTransfer*coarseSeconds,
                -coarseLimit,coarseLimit)
        end
        local coarseRollP=math.min(cap*rollBoost,math.max(0,math.abs(dampedRoll)-coarseThreshold)*perBlock*rollBoost)
        local coarsePitchP=math.min(cap*pitchBoost,math.max(0,math.abs(dampedPitchError)-coarseThreshold)*perBlock*pitchBoost)
        -- Rate damping: oppose the tilt's motion over one response horizon so
        -- the learned (integral) correction cannot keep swinging the ship.
        local dampingGain=finite(c.level_damping_gain) and clamp(c.level_damping_gain,0,10) or 1
        local rollDamping=coarseEngaged.roll and clamp(-rates.roll*lead*perBlock*rollBoost*dampingGain,-cap*rollBoost,cap*rollBoost) or 0
        local pitchDamping=coarseEngaged.pitch and clamp(-rates.pitch*lead*perBlock*pitchBoost*dampingGain,-cap*pitchBoost,cap*pitchBoost) or 0
        coarse.roll=-((dampedRoll>0 and 1 or (dampedRoll<0 and -1 or 0)))*coarseRollP+coarseIntegral.roll+rollDamping
        coarse.pitch=(dampedPitchError>0 and 1 or (dampedPitchError<0 and -1 or 0))*coarsePitchP+coarseIntegral.pitch+pitchDamping
    end
    local previousCoarse=self.coarseSteamTrim or {roll=0,pitch=0}
    local rollStep,pitchStep=trimRate*coarseSeconds*rollBoost,trimRate*coarseSeconds*pitchBoost
    self.coarseSteamTrim=coarseFresh and {
        roll=(previousCoarse.roll or 0)+clamp(coarse.roll-(previousCoarse.roll or 0),-rollStep,rollStep),
        pitch=(previousCoarse.pitch or 0)+clamp(coarse.pitch-(previousCoarse.pitch or 0),-pitchStep,pitchStep)} or previousCoarse
    self.trimStatus={active=true,rollHeightError=-roll,pitchHeightError=pitchError,
        foreAftHeightDifferenceBlocks=2*measuredPitch,manualTargetForeAftHeightDifferenceBlocks=manualBias,
        levelIndicated=levelSpread<=levelTolerance,levelSpreadBlocks=levelSpread,
        levelToleranceBlocks=levelTolerance,
        fineAuthorityLimited=limited,authorityLimited=limited,reason=limited and "TRIM AUTHORITY EXHAUSTED" or "TRIM PID ACTIVE",
        coarseSteamTrimRoll=self.coarseSteamTrim.roll,coarseSteamTrimPitch=self.coarseSteamTrim.pitch,
        coarseSteamTrimActive=false,coarseSteamTrimLimited=false,coarseSteamTrimReason=coarseFresh and nil or coarseFreshReason,
        rollIntegral=self.rollTrim.i,pitchIntegral=self.pitchTrim.i,
        rollBoost=rollBoost,pitchBoost=pitchBoost,levelingWarning=levelingWarning}
    return true
end

-- Apply a symmetric steam-only differential to an untrimmed common-demand
-- map. Equal verified raw-lift capacity in all four quadrants lets paired
-- integer offsets preserve requested total support exactly. A single shared
-- scale honors the tightest provider/floor/quadrant-capacity bound.
-- Summary: Apply a symmetric steam-only differential to an untrimmed common-demand map. Equal verified raw-lift capacity in all four quadrants lets paired integer offsets preserve requested total support exactly. A single shared scale honors the tightest provider/floor/quadrant-capacity bound.
function Leveling:applyCoarseSteamTrim(io,baseMaps,model,now)
    local result={}
    for _,q in ipairs(QUADS) do
        result[q]={}
        for name,value in pairs(baseMaps[q] or {}) do result[q][name]=value end
    end
    local status=self.trimStatus
    if not status then return result,{} end
    status.coarseSteamTrimActive=false
    status.coarseSteamTrimLimited=false
    local roll=self.coarseSteamTrim and self.coarseSteamTrim.roll or 0
    local pitch=self.coarseSteamTrim and self.coarseSteamTrim.pitch or 0
    status.coarseSteamTrimRoll=roll;status.coarseSteamTrimPitch=pitch
    local aligned,alignmentReason=self:coarseTrimSamplesAligned(io,now)
    if not aligned then status.coarseSteamTrimReason=alignmentReason end

    local steamStrength=self.config.verified_gas_lift_strengths and
        self.config.verified_gas_lift_strengths.steam
    if not finite(steamStrength) or steamStrength<=0 then
        status.coarseSteamTrimReason="VERIFIED STEAM LIFT STRENGTH UNAVAILABLE";return result,{}
    end
    local providers,strengthSums,rawTotals={},{},{ }
    local strengthReference
    for _,q in ipairs(QUADS) do
        local node=io.nodes[q];providers[q]={};strengthSums[q]=0;rawTotals[q]=0
        for name,p in pairs(node.providers or {}) do
            local amount=baseMaps[q] and baseMaps[q][name]
            local strength=configuredProviderStrength(self.config,p)
            if not finite(amount) or amount<0 or amount%1~=0 or not finite(strength) or strength<=0 then
                status.coarseSteamTrimReason="STEAM TRIM TARGET / STRENGTH UNAVAILABLE";return result,{}
            end
            rawTotals[q]=rawTotals[q]+amount*strength
            if p.controlRole=="bulk" and p.gasType=="steam" and p.gasTypeValid==true and
                p.present==true and p.writable==true and p.targetValid==true and
                p.signalValid==true and p.signalStrength==15 and p.attachedValid==true and p.attached==true and
                finite(p.maxTarget) and finite(p.minimumNonzeroTarget) then
                providers[q][#providers[q]+1]={name=name,p=p,amount=amount,strength=strength}
                strengthSums[q]=strengthSums[q]+strength
            end
        end
        if #providers[q]==0 then status.coarseSteamTrimReason="ACTIVE STEAM AUTHORITY UNAVAILABLE";return result,{} end
        if not strengthReference then strengthReference=strengthSums[q]
        elseif math.abs(strengthSums[q]-strengthReference)>math.max(1e-7,strengthReference*1e-6) then
            status.coarseSteamTrimReason="STEAM AUTHORITY DOES NOT BALANCE BY QUADRANT";return result,{}
        end
    end

    -- Pair symmetry makes FL/BR and FR/BL equal-and-opposite even after
    -- integer quantization, preserving the total steam lift request.
    local requested={FL=roll+pitch,FR=pitch-roll,BL=roll-pitch,BR=-roll-pitch}
    local availableScale=1
    for _,q in ipairs(QUADS) do
        local delta=requested[q]
        if math.abs(delta)>1e-9 then
            local perVent=math.huge
            for _,entry in ipairs(providers[q]) do
                local p,amount=entry.p,entry.amount
                local floor=math.max(p.minimumNonzeroTarget,p.minTarget or p.minimumNonzeroTarget)
                local headroom=delta>0 and (p.maxTarget-amount) or (amount-floor)
                perVent=math.min(perVent,math.max(0,headroom))
            end
            if delta>0 and model and finite(model.rawPerQuadrantMaximum) then
                perVent=math.min(perVent,math.max(0,(model.rawPerQuadrantMaximum-rawTotals[q])/strengthSums[q]))
            end
            availableScale=math.min(availableScale,perVent/math.abs(delta))
        end
    end
    availableScale=clamp(availableScale,0,1)
    local steps={}
    for _,q in ipairs(QUADS) do
        local delta=requested[q]*availableScale
        steps[q]=delta<0 and -math.floor(-delta+1e-9) or math.floor(delta+1e-9)
    end
    -- Protect exact paired symmetry if a floating-point boundary is hit.
    steps.BR=-steps.FL;steps.BL=-steps.FR
    for _,q in ipairs(QUADS) do
        local step=steps[q]
        if step~=0 then
            for _,entry in ipairs(providers[q]) do
                result[q][entry.name]=entry.amount+step
            end
            status.coarseSteamTrimActive=true
        end
    end
    status.coarseSteamTrimLimited=availableScale<1-1e-9
    if status.coarseSteamTrimLimited then
        -- Back-calculate the slowly learned correction against the shared
        -- provider/headroom scale so a pinned steam allocator cannot wind up.
        local integral=self.coarseSteamTrimIntegral
        if integral then integral.roll=integral.roll*availableScale;integral.pitch=integral.pitch*availableScale end
    end
    status.authorityLimited=status.fineAuthorityLimited==true and status.coarseSteamTrimLimited
    status.reason=status.authorityLimited and "TRIM AUTHORITY EXHAUSTED" or "TRIM PID ACTIVE"
    if status.coarseSteamTrimLimited then status.coarseSteamTrimReason="STEAM TRIM SCALED TO AVAILABLE HEADROOM"
    elseif aligned then status.coarseSteamTrimReason=nil end
    local applied={}
    for _,q in ipairs(QUADS) do
        applied[q]={}
        for _,entry in ipairs(providers[q]) do
            applied[q][entry.name]=result[q][entry.name]-baseMaps[q][entry.name]
        end
    end
    return result,applied
end


-- Summary: Return the current trim output and learning signals for synchronous diagnostics.
function Leveling:diagnostics()
    return self.trimStatus,self.levelRates,self.coarseSteamTrim,self.coarseSteamTrimIntegral
end

-- Summary: Copy trim state and controller integrals into the existing restart document.
function Leveling:checkpoint(state,copy)
    state.trim=copy(self.trim)
    state.coarseSteamTrim=copy(self.coarseSteamTrim)
    state.coarseSteamTrimIntegral=copy(self.coarseSteamTrimIntegral)
    state.coarseSteamTrimEngaged=copy(self.coarseSteamTrimEngaged)
    state.integrals.roll=self.rollTrim and self.rollTrim.i
    state.integrals.pitch=self.pitchTrim and self.pitchTrim.i
end

-- Summary: Restore trim allocation and bounded integrals from a restart document.
function Leveling:restore(state,copy)
    self:resetTrim()
    self.trim=copy(state.trim or self.trim)
    self.coarseSteamTrim=copy(state.coarseSteamTrim or self.coarseSteamTrim)
    self.coarseSteamTrimIntegral=copy(state.coarseSteamTrimIntegral or self.coarseSteamTrimIntegral)
    self.coarseSteamTrimEngaged=copy(state.coarseSteamTrimEngaged or self.coarseSteamTrimEngaged)
    local integral=state.integrals or {}
    for name,pid in pairs({roll=self.rollTrim,pitch=self.pitchTrim}) do
        if finite(integral[name]) then
            pid.i=clamp(integral[name],-pid.g.integral_limit,pid.g.integral_limit)
        end
    end
end

return Leveling
