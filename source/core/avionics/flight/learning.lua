-- Section: Persistent flight learning | Hover offsets and leveling calibration.
local Mathx=require("avionics.mathx")
local finite=Mathx.finite
local clamp=Mathx.clamp
local Learning={}
local LEVEL_WINDOW_SECONDS=20
local LEVEL_SAMPLE_GAP_SECONDS=3

-- Summary: Own the learned values and save cadence for one Flight instance.
function Learning.new()
    return setmetatable({},{__index=Learning})
end

-- Summary: Load the stored leveling bias and its persistence dependencies.
function Learning:configureLevelMemory(storage,dependencies,path)
    self.levelStorage=storage
    self.levelDependencies=dependencies or {}
    self.levelPath=path or "/avionics/data/level-bias.json"
    self.levelBias=nil
    self.levelBiasSaved=nil
    self.levelWindow=nil
    if type(storage)~="table" or type(storage.readJson)~="function" then return end
    local ok,state=pcall(storage.readJson,self.levelPath,self.levelDependencies)
    if ok and type(state)=="table" and state.schemaVersion==1 and finite(state.roll) and finite(state.pitch) and
        math.abs(state.roll)<=10000 and math.abs(state.pitch)<=10000 then
        self.levelBias={roll=state.roll,pitch=state.pitch}
        self.levelBiasSaved=self.levelBias
    end
end
-- Hover correction memory. The lift model's hover support is a few percent
-- off and the error depends on height (logged ~4.8% near Y 144). The HOLD
-- speed integral learns it each flight; remember it per 20-block band so a
-- new hold starts from it instead of relearning during the approach.
local HOVER_BAND_BLOCKS=20
local function hoverBandKey(altitude) return tostring(math.floor(altitude/HOVER_BAND_BLOCKS)*HOVER_BAND_BLOCKS) end
-- Section: Persistent learning | Validated calibration and retained operating records.
-- Summary: Load learned hover offsets and configure their persistence.
function Learning:configureHoverMemory(storage,dependencies,path)
    self.hoverStorage=storage
    self.hoverDependencies=dependencies or {}
    self.hoverPath=path or "/avionics/data/hover-offset.json"
    self.hoverOffsets={}
    if type(storage)~="table" or type(storage.readJson)~="function" then return end
    local ok,state=pcall(storage.readJson,self.hoverPath,self.hoverDependencies)
    if ok and type(state)=="table" and state.schemaVersion==1 and type(state.bands)=="table" then
        for key,entry in pairs(state.bands) do
            if tonumber(key) and type(entry)=="table" and finite(entry.offset) and math.abs(entry.offset)<=0.15 then
                self.hoverOffsets[tostring(key)]={offset=entry.offset,samples=finite(entry.samples) and entry.samples or 1}
            end
        end
    end
end
-- Summary: Select the offset in the exact band or the nearest band at most 40 blocks away.
function Learning:learnedHoverOffset(altitude)
    if not finite(altitude) or type(self.hoverOffsets)~="table" then return nil end
    local key=hoverBandKey(altitude)
    if self.hoverOffsets[key] then return self.hoverOffsets[key].offset end
    local best,bestDistance
    for band,entry in pairs(self.hoverOffsets) do
        local distance=math.abs(tonumber(band)-tonumber(key))
        if distance<=2*HOVER_BAND_BLOCKS and (not bestDistance or distance<bestDistance) then
            best,bestDistance=entry.offset,distance
        end
    end
    return best
end
-- Summary: Update learned hover offsets from stable measured hover conditions.
function Learning:rememberHoverOffset(v,phase,target,desiredRatio,actualRatio,now,inner)
    local g=inner and inner.g
    local settled=phase=="READY" and finite(v.altitude) and finite(v.verticalSpeed) and
        math.abs(v.verticalSpeed)<=0.05 and finite(target) and math.abs(target-v.altitude)<=1.5 and
        finite(actualRatio) and finite(desiredRatio) and math.abs(actualRatio-desiredRatio)<=0.005 and
        g and finite(g.ki) and g.ki>0 and finite(inner.i)
    if not settled then self.hoverSettledSince=nil;return end
    self.hoverSettledSince=self.hoverSettledSince or now
    if now-self.hoverSettledSince<15 then return end
    local learned=clamp(g.ki*inner.i,-0.15,0.15)
    self.hoverOffsets=self.hoverOffsets or {}
    local key=hoverBandKey(v.altitude)
    local entry=self.hoverOffsets[key]
    if entry then entry.offset=entry.offset*0.7+learned*0.3;entry.samples=math.min(1000,(entry.samples or 1)+1)
    else self.hoverOffsets[key]={offset=learned,samples=1} end
    if self.hoverWritePending or (self.hoverAttemptAt and now-self.hoverAttemptAt<30) then return end
    local storage=self.hoverStorage
    if type(storage)=="table" and type(storage.writeJson)=="function" then
        self.hoverAttemptAt=now
        self.hoverWritePending=true
        local called,saved=pcall(storage.writeJson,self.hoverPath or "/avionics/data/hover-offset.json",
            {schemaVersion=1,bandBlocks=HOVER_BAND_BLOCKS,bands=self.hoverOffsets},self.hoverDependencies)
        self.hoverWritePending=false
        if called and saved then self.hoverSavedAt=now end
    end
end
-- Summary: Average consecutive steady trim samples over 20 seconds before saving.
-- Integrate between fresh samples so different acknowledgement cadences have equal weight per second.
function Learning:observeLevelBias(trim,steady,now)
    if not steady or not trim or not finite(trim.roll) or not finite(trim.pitch) or not finite(now) then
        self.levelWindow=nil
        return
    end
    local window=self.levelWindow
    local elapsed=window and now-window.at
    if elapsed==0 then return end
    if not elapsed or elapsed<0 or elapsed>LEVEL_SAMPLE_GAP_SECONDS then
        self.levelWindow={startedAt=now,at=now,roll=trim.roll,pitch=trim.pitch,rollSum=0,pitchSum=0}
        return
    end
    window.rollSum=window.rollSum+(window.roll+trim.roll)*0.5*elapsed
    window.pitchSum=window.pitchSum+(window.pitch+trim.pitch)*0.5*elapsed
    window.at,window.roll,window.pitch=now,trim.roll,trim.pitch
    local duration=now-window.startedAt
    if duration<LEVEL_WINDOW_SECONDS then return end
    self.levelWindow={startedAt=now,at=now,roll=trim.roll,pitch=trim.pitch,rollSum=0,pitchSum=0}
    self:rememberLevelBias({roll=window.rollSum/duration,pitch=window.pitchSum/duration},now)
end

-- Summary: Persist a qualified leveling average, with a 60-second retry cadence.
function Learning:rememberLevelBias(trim,now)
    if not trim or not finite(trim.roll) or not finite(trim.pitch) or self.levelWritePending then return end
    local last=self.levelBiasSaved
    local attemptedAt=self.levelAttemptAt
    if attemptedAt and finite(now) and now-attemptedAt<60 then return end
    if last and not self.levelWriteFailed and math.abs(last.roll-trim.roll)<1 and
        math.abs(last.pitch-trim.pitch)<1 then return end
    local roll,pitch=trim.roll,trim.pitch
    self.levelBias={roll=roll,pitch=pitch}
    local write=self.levelStorage and self.levelStorage.writeJson
    self.levelAttemptAt=finite(now) and now or 0
    if type(write)=="function" then
        self.levelWritePending=true
        local called,saved=pcall(write,self.levelPath,{schemaVersion=1,roll=roll,pitch=pitch},self.levelDependencies)
        self.levelWritePending=false
        self.levelWriteFailed=not (called and saved)
        if not self.levelWriteFailed then
            self.levelBiasSaved={roll=roll,pitch=pitch,at=self.levelAttemptAt}
        end
    else
        self.levelWriteFailed=true
    end
end

return Learning
