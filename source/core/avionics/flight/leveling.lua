-- Section: Leveling | Chamber measurements, trim controllers and bulk allocation.
local Mathx=require("avionics.mathx")
local PID=require("avionics.pid")
local configuredProviderStrength=require("avionics.flight.lift_model").providerStrength
local finite,clamp=Mathx.finite,Mathx.clamp
local Leveling={manualMinimum=-2,manualMaximum=2}
local MANUAL_TRIM_MIN,MANUAL_TRIM_MAX=Leveling.manualMinimum,Leveling.manualMaximum
local QUADS={"FL","FR","BL","BR"}
local STEAM_FAST_GAIN=16 -- Cubic metres per chamber per block of height error.
local STEAM_FAST_LIMIT=96 -- Cubic metres per chamber.
Leveling.FORCE_LEVEL_HANDOFF=20 -- Blocks of chamber spread.
local STEAM_DAMPING_SECONDS=3
local VERTICAL_DRAG_DEADBAND=0.2 -- Blocks per second around hover.
local VERTICAL_DRAG_PITCH_GAIN=20 -- Cubic metres per chamber for each 1 b/s of excess vertical speed.
local VERTICAL_DRAG_PITCH_LIMIT=64 -- Cubic metres per chamber.
local STEAM_BIAS_DWELL_SECONDS=6
local STEAM_BIAS_MAX_AXIS_RATE=0.1 -- Blocks per second.
local STEAM_BIAS_GAIN=3 -- Cubic metres per chamber per second per block of error.
-- Half the fore/aft height difference. On Amaryllis these are roughly 4 and 2 degrees.
local PITCH_RECOVERY_ENTER=8
local PITCH_RECOVERY_EXIT=4
local PITCH_RECOVERY_DWELL_SECONDS=3
local PITCH_RECOVERY_GAIN_MULTIPLIER=1.5
local STEAM_BIAS_SLEW=24 -- Cubic metres per chamber per second.
local STEAM_BIAS_LIMIT=8000 -- Cubic metres per chamber, before measured headroom.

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
    self.steamBiasDwell=nil
    self.steamBiasBefore=nil
    if not preserveCoarse then
        self.coarseSteamTrim={roll=0,pitch=0}
        self.coarseSteamTrimIntegral={roll=0,pitch=0}
        self.coarseSteamTrimEngaged={roll=false,pitch=false}
        self.steamBiasApplied=nil
    end
end

-- Summary: Observe chamber-height rates for fast feedback and reject accumulated dwell after a sample gap.
local function measureRates(self,roll,pitch,now,maxGap)
    local rates=self.levelRates
    local elapsed=rates and finite(now) and finite(rates.at) and now-rates.at or nil
    if not elapsed or elapsed<0 or elapsed>maxGap then
        rates={roll=0,pitch=0,lastRoll=roll,lastPitch=pitch,at=now}
        self.levelRates=rates
        self.steamBiasDwell=nil
    elseif elapsed>0 then
        local filter=self.config.trim_pid.derivative_filter_seconds
        filter=finite(filter) and filter or 2
        local alpha=elapsed/(filter+elapsed)
        rates.roll=rates.roll+alpha*((roll-rates.lastRoll)/elapsed-rates.roll)
        rates.pitch=rates.pitch+alpha*((pitch-rates.lastPitch)/elapsed-rates.pitch)
        rates.lastRoll,rates.lastPitch,rates.at=roll,pitch,now
    end
    return rates,elapsed
end

-- Summary: Compute fast steam corrections and advance the slow gas bias only after persistent low-rate error.
function Leveling:updateSteamTrim(io,axes,levelSpread,levelTolerance,now,run)
    local aligned,reason=self:coarseTrimSamplesAligned(io,now)
    local desired=self.coarseSteamTrimIntegral
    local dragPitch=0
    local braking=false
    self.steamBiasBefore=nil
    if aligned then
        local vessel=io.vessel
        local stale=io.config.network.sensor_stale_seconds
        if run and run.airborne and vessel and vessel.valid==true and
            finite(vessel.at) and now>=vessel.at and now-vessel.at<=stale and finite(vessel.verticalSpeed) then
            -- Drag aft of the center of mass pitches the bow up in ascent
            -- and down in descent. Move steam lift in the opposite direction.
            local speed=vessel.verticalSpeed
            local excess=math.max(0,math.abs(speed)-VERTICAL_DRAG_DEADBAND)
            local amount=math.min(VERTICAL_DRAG_PITCH_LIMIT,excess*VERTICAL_DRAG_PITCH_GAIN)
            dragPitch=speed>0 and -amount or amount
        end
        local rates,elapsed=measureRates(self,axes.roll,axes.pitch,now,3)
        local dt=elapsed and elapsed>0 and elapsed<=3 and elapsed or 0
        local errors={roll=-axes.roll,pitch=axes.pitchTarget-axes.pitch}
        local deadband=run and run.forceLevel and math.min(self.config.trim_deadband_blocks,0.15) or self.config.trim_deadband_blocks
        local applied=self.steamBiasApplied or {roll=desired.roll,pitch=desired.pitch}
        self.steamBiasApplied=applied
        self.steamBiasDwell=self.steamBiasDwell or {}
        self.steamBiasBefore={roll=desired.roll,pitch=desired.pitch,appliedRoll=applied.roll,appliedPitch=applied.pitch}
        for _,axis in ipairs({"roll","pitch"}) do
            local error,rate=errors[axis],rates[axis]
            local direction=error<0 and -1 or 1
            local demand=direction*math.max(0,math.abs(error)-deadband)
            local dwell=self.steamBiasDwell[axis]
            -- Keep drag and residual transit tilt out of the learned hover bias.
            if run and (run.phase=="READY" or (run.launchLevelTarget and run.launchAirborne)) and
                (axis~="pitch" or dragPitch==0) and dt>0 and math.abs(rate)<=STEAM_BIAS_MAX_AXIS_RATE and demand~=0 then
                if not dwell or dwell.direction~=direction then
                    dwell={at=now,direction=direction,recovering=false}
                    self.steamBiasDwell[axis]=dwell
                end
                local gain=STEAM_BIAS_GAIN
                local dwellSeconds=STEAM_BIAS_DWELL_SECONDS
                if axis=="pitch" and run.phase=="READY" then
                    local threshold=dwell.recovering and PITCH_RECOVERY_EXIT or PITCH_RECOVERY_ENTER
                    dwell.recovering=math.abs(error)>=threshold
                    if dwell.recovering then
                        -- Positive projected error along the current demand keeps the boost
                        -- engaged. Reduce it as pitch motion closes the gap to level.
                        local projected=direction*(error-STEAM_DAMPING_SECONDS*rate)
                        local weight=clamp((projected-PITCH_RECOVERY_EXIT)/
                            (PITCH_RECOVERY_ENTER-PITCH_RECOVERY_EXIT),0,1)
                        gain=gain*(1+(PITCH_RECOVERY_GAIN_MULTIPLIER-1)*weight)
                        dwellSeconds=dwellSeconds-(dwellSeconds-PITCH_RECOVERY_DWELL_SECONDS)*weight
                    end
                end
                if now-dwell.at>=dwellSeconds then
                    local shift=clamp(demand*gain,-STEAM_BIAS_SLEW,STEAM_BIAS_SLEW)*dt
                    desired[axis]=clamp(desired[axis]+shift,-STEAM_BIAS_LIMIT,STEAM_BIAS_LIMIT)
                end
            else
                self.steamBiasDwell[axis]=nil
            end
            local step=STEAM_BIAS_SLEW*dt
            applied[axis]=applied[axis]+clamp(desired[axis]-applied[axis],-step,step)
            local projected=demand-STEAM_DAMPING_SECONDS*rate
            -- A reversed projected demand opposes the remaining motion even
            -- inside the deadband. Publish the fast term separately from bias.
            if run and run.forceLevel and projected*rate<0 and projected*demand<=0 then
                braking=true
            end
            local fast=STEAM_FAST_GAIN*projected
            local limit=STEAM_FAST_LIMIT
            -- Boost only while predicted motion still calls for this correction.
            -- Leave braking and long-term bias learning at normal authority.
            if run and run.forceLevel and levelSpread>1 and projected*demand>0 then
                local weight=clamp(levelSpread-1,0,1)
                fast=fast*(1+0.5*weight)
                -- Release extra authority as the spread closes from 40 to 20 blocks.
                -- A closing axis also sheds the boost before projected overshoot.
                local recovery=clamp((levelSpread-Leveling.FORCE_LEVEL_HANDOFF)/Leveling.FORCE_LEVEL_HANDOFF,0,1)
                limit=limit*(1+recovery*clamp(projected/demand,0,1))
            end
            self.coarseSteamTrim[axis]=applied[axis]+clamp(fast,-limit,limit)
        end
    else
        self.steamBiasDwell=nil
        self.levelRates=nil
    end
    self.trimStatus={active=true,levelBraking=braking,rollHeightError=-axes.roll,pitchHeightError=axes.pitchTarget-axes.pitch,
        foreAftHeightDifferenceBlocks=2*axes.pitch,manualTargetForeAftHeightDifferenceBlocks=axes.manualBias,
        levelIndicated=levelSpread<=levelTolerance,levelSpreadBlocks=levelSpread,levelToleranceBlocks=levelTolerance,
        coarseSteamTrimRoll=self.coarseSteamTrim.roll,coarseSteamTrimPitch=self.coarseSteamTrim.pitch+dragPitch,
        verticalDragPitchTrim=dragPitch,
        coarseSteamTrimActive=false,coarseSteamTrimLimited=false,coarseSteamTrimReason=reason,
        fineAuthorityLimited=false,authorityLimited=false,reason="STEAM TRIM ACTIVE"}
    return true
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

-- Check the fixed gas split against fresh inventory and prime rate feedback for immediate braking.
function Leveling:balanceFilled(io,balance,now)
    local axes=Leveling.measureAxes(io,self.config)
    if not axes or not self:coarseTrimSamplesAligned(io,now) then
        self.levelRates=nil
        return false
    end
    measureRates(self,axes.roll,axes.pitch,now,3)
    local low,high=math.huge,-math.huge
    local filled=true
    for _,q in ipairs(QUADS) do
        local y=axes.heights[q]
        low=math.min(low,y)
        high=math.max(high,y)
        local balloon=io.nodes[q].balloon or {}
        local target=balance.limits and balance.limits[q] or balance.amount
        if not balloon.gasMixValid or not finite(balloon.gasMixAmount) or
            math.abs(balloon.gasMixAmount-target)>math.max(5,target*0.01) then
            filled=false
        end
    end
    self.trimStatus={active=true,levelSpreadBlocks=high-low,levelToleranceBlocks=1,
        pitchHeightError=-axes.pitch,rollHeightError=-axes.roll,
        reason="EQUALIZING CHAMBERS",balanceTarget=balance.amount}
    return filled
end

-- Count two seconds of aligned, near-level readings with low relative chamber speeds.
function Leveling:levelStable(io,run,now)
    local status=self.trimStatus
    status.stableSeconds=0
    if status.levelSpreadBlocks>1 or not self:coarseTrimSamplesAligned(io,now) then
        run.levelSample=nil
        return false
    end
    local axes=Leveling.measureAxes(io,self.config)
    if not axes then run.levelSample=nil;return false end
    local mean,stamp=0,math.huge
    for _,q in ipairs(QUADS) do
        mean=mean+axes.heights[q]/4
        stamp=math.min(stamp,io.nodes[q].lastSeen)
    end
    local prev=run.levelSample
    if prev and stamp==prev.at then
        status.stableSeconds=prev.at-prev.since
        return false
    end
    local elapsed=prev and stamp-prev.at or 0
    local steady=elapsed>0 and elapsed<=2
    -- Remove common vertical motion and reject rocking on either axis.
    for _,q in ipairs(QUADS) do
        local offset=axes.heights[q]-mean
        if steady and math.abs(offset-prev[q])>0.1*elapsed then steady=false end
        axes.heights[q]=offset
    end
    run.levelSample=axes.heights
    run.levelSample.at=stamp
    run.levelSample.since=steady and prev.since or stamp
    status.stableSeconds=stamp-run.levelSample.since
    return status.stableSeconds>=2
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
            local lifted=run.launchLevelTarget and run.launchAirborne or
                not run.launchLevelTarget and (v.altitude>=run.groundAltitude+1 or (finite(ratio) and ratio>=0.97))
            if lifted then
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
    if run and run.forceLevel then
        c=setmetatable({manual_fore_aft_trim_blocks=0,trim_deadband_blocks=math.min(c.trim_deadband_blocks,0.15)},{__index=c})
    end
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
    local boostStart=finite(c.level_boost_start_blocks) and c.level_boost_start_blocks>0 and c.level_boost_start_blocks or 0.5
    -- Report sustained tilt in either controller once leveling has had time to act.
    local largestTilt=math.max(math.abs(measuredRoll),math.abs(pitchTarget-measuredPitch))
    if run and run.phase=="READY" and largestTilt>boostStart then
        self.levelTiltSince=self.levelTiltSince or now
    else self.levelTiltSince=nil end
    local levelingWarning=self.levelTiltSince and finite(now) and now-self.levelTiltSince>=120 and
        "TILT UNCORRECTED 2 MIN: CHECK LOAD OR LEVEL VESSEL" or nil
    if run then
        local updated=self:updateSteamTrim(io,axes,levelSpread,levelTolerance,now,run)
        self.trimStatus.levelingWarning=levelingWarning
        return updated
    end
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
    -- Large-tilt boost: beyond level_boost_start_blocks of tilt, steam leveling
    -- (slew, learned transfer, proportional cap and damping) scales with the
    -- tilt, up to level_boost_max, per axis.
    local boostMax=finite(c.level_boost_max) and clamp(c.level_boost_max,1,20) or 10
    local function axisBoost(tilt)
        local tiltBoost=math.abs(tilt)>boostStart and clamp(math.abs(tilt)/boostStart,1,boostMax) or 1
        return tiltBoost
    end
    local rollBoost=axisBoost(measuredRoll)
    local pitchBoost=axisBoost(pitchTarget-measuredPitch)
    local coarseThreshold=fineBlocks
    -- Steam lift answers a vent change only after the envelope fills, so
    -- correcting the present tilt overshoots: the ship swings past level
    -- and the correction chases it (pitch-up, nosedive, repeat). Act on the
    -- tilt predicted one envelope response time ahead instead; this damps
    -- the swing and releases the correction while still tilted but recovering.
    -- Rates use the real time between samples; the PID dt can be shorter
    -- than the actual gap when commands wait on slow chamber ACKs.
    local rates=measureRates(self,measuredRoll,measuredPitch,now,15)
    local lead=clamp(finite(c.level_lead_seconds) and c.level_lead_seconds>0 and c.level_lead_seconds or
        5,1,30)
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
function Leveling:applyCoarseSteamTrim(io,baseMaps,model,now,aggregate)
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
    local aligned,alignmentReason=self:coarseTrimSamplesAligned(io,now)
    if not aligned then status.coarseSteamTrimReason=alignmentReason end
    if aggregate and aligned then pitch=pitch+(status.verticalDragPitchTrim or 0) end
    status.coarseSteamTrimRoll=roll
    status.coarseSteamTrimPitch=pitch

    -- Restore a candidate slow step when the allocator cannot deliver it.
    local function rejectBiasStep()
        local before=self.steamBiasBefore
        if not aggregate or not before then return end
        self.coarseSteamTrimIntegral.roll,self.coarseSteamTrimIntegral.pitch=before.roll,before.pitch
        self.steamBiasApplied.roll,self.steamBiasApplied.pitch=before.appliedRoll,before.appliedPitch
        self.steamBiasBefore=nil
    end
    local function unavailable(message)
        rejectBiasStep()
        status.coarseSteamTrimReason=message
        return result,{}
    end
    local steamStrength=self.config.verified_gas_lift_strengths and
        self.config.verified_gas_lift_strengths.steam
    if not finite(steamStrength) or steamStrength<=0 then
        return unavailable("VERIFIED STEAM LIFT STRENGTH UNAVAILABLE")
    end
    local providers,strengthSums,rawTotals={},{},{ }
    local strengthReference
    for _,q in ipairs(QUADS) do
        local node=io.nodes[q];providers[q]={};strengthSums[q]=0;rawTotals[q]=0
        for name,p in pairs(node.providers or {}) do
            local amount=baseMaps[q] and baseMaps[q][name]
            local strength=configuredProviderStrength(self.config,p)
            if not finite(amount) or amount<0 or amount%1~=0 or not finite(strength) or strength<=0 then
                return unavailable("STEAM TRIM TARGET / STRENGTH UNAVAILABLE")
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
        if #providers[q]==0 then return unavailable("ACTIVE STEAM AUTHORITY UNAVAILABLE") end
        if not strengthReference then strengthReference=strengthSums[q]
        elseif not aggregate and math.abs(strengthSums[q]-strengthReference)>math.max(1e-7,strengthReference*1e-6) then
            return unavailable("STEAM AUTHORITY DOES NOT BALANCE BY QUADRANT")
        end
    end

    -- Pair symmetry makes FL/BR and FR/BL equal-and-opposite even after
    -- integer quantization, preserving the total steam lift request.
    local requested={FL=roll+pitch,FR=pitch-roll,BL=roll-pitch,BR=-roll-pitch}
    local availableScale=1
    for _,q in ipairs(QUADS) do
        local delta=requested[q]
        if math.abs(delta)>1e-9 then
            local headroom=aggregate and 0 or math.huge
            for _,entry in ipairs(providers[q]) do
                local p,amount=entry.p,entry.amount
                local floor=math.max(p.minimumNonzeroTarget,p.minTarget or p.minimumNonzeroTarget)
                local capacity=math.max(0,delta>0 and (p.maxTarget-amount) or (amount-floor))
                if aggregate then
                    entry.headroom=math.floor(capacity)
                    headroom=headroom+entry.headroom
                else
                    headroom=math.min(headroom,capacity)
                end
            end
            if delta>0 and model and finite(model.rawPerQuadrantMaximum) then
                local strength=aggregate and steamStrength or strengthSums[q]
                local capacity=math.max(0,(model.rawPerQuadrantMaximum-rawTotals[q])/strength)
                headroom=math.min(headroom,aggregate and math.floor(capacity) or capacity)
            end
            availableScale=math.min(availableScale,headroom/math.abs(delta))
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
            local eligible=providers[q]
            if aggregate then
                -- Spread integer changes evenly, with stable names breaking ties.
                table.sort(eligible,function(a,b)
                    if a.headroom==b.headroom then return a.name<b.name end
                    return a.headroom<b.headroom
                end)
                local remaining=math.abs(step)
                local sign=step<0 and -1 or 1
                for i,entry in ipairs(eligible) do
                    local shift=math.min(entry.headroom,math.floor(remaining/(#eligible-i+1)))
                    result[q][entry.name]=entry.amount+shift*sign
                    remaining=remaining-shift
                end
            else
                for _,entry in ipairs(eligible) do
                    result[q][entry.name]=entry.amount+step
                end
            end
            status.coarseSteamTrimActive=true
        end
    end
    status.coarseSteamTrimLimited=availableScale<1-1e-9
    if status.coarseSteamTrimLimited then
        -- Back-calculate the slowly learned correction against the shared
        -- provider/headroom scale so a pinned steam allocator cannot wind up.
        local integral=self.coarseSteamTrimIntegral
        if aggregate then rejectBiasStep()
        elseif integral then integral.roll=integral.roll*availableScale;integral.pitch=integral.pitch*availableScale end
    end
    self.steamBiasBefore=nil
    status.authorityLimited=(aggregate or status.fineAuthorityLimited==true) and status.coarseSteamTrimLimited
    status.reason=status.authorityLimited and "TRIM AUTHORITY EXHAUSTED" or (aggregate and "STEAM TRIM ACTIVE" or "TRIM PID ACTIVE")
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
    state.steamTrimGasPerChamber=true
    state.steamBiasApplied=copy(self.steamBiasApplied)
    state.integrals.roll=self.rollTrim and self.rollTrim.i
    state.integrals.pitch=self.pitchTrim and self.pitchTrim.i
end

-- Summary: Restore trim allocation and bounded integrals from a restart document.
function Leveling:restore(state,copy)
    self:resetTrim()
    if state.steamTrimGasPerChamber~=true then return end
    self.trim=copy(state.trim or self.trim)
    self.coarseSteamTrim=copy(state.coarseSteamTrim or self.coarseSteamTrim)
    self.coarseSteamTrimIntegral=copy(state.coarseSteamTrimIntegral or self.coarseSteamTrimIntegral)
    self.coarseSteamTrimEngaged=copy(state.coarseSteamTrimEngaged or self.coarseSteamTrimEngaged)
    self.steamBiasApplied=copy(state.steamBiasApplied)
    local integral=state.integrals or {}
    for name,pid in pairs({roll=self.rollTrim,pitch=self.pitchTrim}) do
        if finite(integral[name]) then
            pid.i=clamp(integral[name],-pid.g.integral_limit,pid.g.integral_limit)
        end
    end
end

return Leveling
