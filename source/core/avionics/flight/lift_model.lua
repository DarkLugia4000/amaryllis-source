-- Section: Lift model | Verified provider capacity, pressure and target caps.
local Mathx=require("avionics.mathx")
local LiftModel={}
local finite=Mathx.finite
local clamp=Mathx.clamp
local QUADS={"FL","FR","BL","BR"}

-- Summary: Retain the eight-vent fallback for an installation without provider discovery.
function LiftModel.steamCount(node)
    return node and node.steamCount or 8
end

-- Summary: Copy provider target maps without retaining writable references to caller data.
local function cloneMap(value)
    if type(value)~="table" then return value end
    local result={}
    for key,item in pairs(value) do result[key]=cloneMap(item) end
    return result
end

function LiftModel.airPressure(v)
    local p=v.environment and v.environment.airPressure
    return finite(p) and p>0 and p or nil
end
-- Summary: Resolve the configured activation level for a provider role.
function LiftModel.providerStrength(config,provider)
    local strengths=config.verified_gas_lift_strengths or {}
    if provider.gasTypeValid and type(provider.gasType)=="string" then return strengths[provider.gasType] end
    -- An OFF provider is blind. Capacity planning can use its verified role's
    -- configured gas model without claiming a live gas-type measurement.
    if provider.present and provider.writable and provider.signalValid and finite(provider.signalStrength) and provider.signalStrength<=1 then
        if provider.controlRole=="bulk" then return strengths.steam end
        if provider.controlRole=="fine" then return strengths.default end
    end
end
function LiftModel.copyMaps(maps)
    local out={}
    for q,targets in pairs(maps or {}) do out[q]=cloneMap(targets) end
    return out
end
local BALANCED_LIFT_MATCH_FRACTION=0.05

-- Summary: Calculate balanced chamber support bounds from verified provider capacity.
function LiftModel.capacity(config,io,targetY,now)
    local function unavailable(reason)
        return {phase="UNAVAILABLE",reason=reason,targetSupportKnown=false,
            targetUnreachable=false},reason
    end
    local strengths=config and config.verified_gas_lift_strengths
    if type(strengths)~="table" then
        return unavailable("VERIFIED GAS LIFT STRENGTHS UNAVAILABLE")
    end
    now=now or (io.nowSeconds and io:nowSeconds()) or 0
    local vessel=io.vessel or {}
    if not finite(targetY) then targetY=vessel.altitude end
    local capacities,liftSum={},0
    local weakest,limiting=nil,nil
    local maxStrengthByQuadrant={}
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        if not node or (io.nodeFresh and not io:nodeFresh(q,now)) then
            return unavailable(q.." CAPACITY STATUS STALE")
        end
        local balloon=node.balloon or {}
        if balloon.hasBalloonValid~=true or balloon.hasBalloon~=true then
            return unavailable(q.." BALLOON ATTACHMENT NOT VERIFIED")
        end
        if balloon.capacityValid~=true or not finite(balloon.capacity) or balloon.capacity<=0 then
            return unavailable(q.." BALLOON CAPACITY UNAVAILABLE")
        end
        if balloon.gasMixValid~=true or type(balloon.gasMix)~="table" or
            balloon.liftValid~=true or not finite(balloon.lift) then
            return unavailable(q.." LIFT / COMPOSITION READBACK UNAVAILABLE")
        end
        local source=type(balloon.source)=="string" and node.providers and node.providers[balloon.source]
        if not source or source.present~=true or source.writable~=true or source.controlRole~="bulk" or
            source.signalValid~=true or source.signalStrength~=15 or
            source.attachedValid~=true or source.attached~=true or not source.gasTypeValid or
            (source.activeSupported==true and (source.activeValid~=true or source.active~=true)) or
            type(source.gasType)~="string" or not finite(balloon.gasMix[source.gasType]) or
            balloon.gasMix[source.gasType]<=0 then
            return unavailable(q.." WAITING FOR BULK ENVELOPE CAPACITY")
        end
        local expectedLift,gasAmount,positiveGases=0,0,0
        for gas,amount in pairs(balloon.gasMix) do
            if type(gas)~="string" or not finite(amount) or amount<0 then
                return unavailable(q.." GAS MIX INVALID")
            end
            if amount>0 then
                local strength=strengths[gas]
                if not finite(strength) or strength<=0 then
                    return unavailable(q.." LIFT STRENGTH UNVERIFIED FOR "..gas:sub(1,32))
                end
                expectedLift=expectedLift+amount*strength
                gasAmount=gasAmount+amount
                positiveGases=positiveGases+1
            end
        end
        if gasAmount<=0 or positiveGases==0 or not finite(expectedLift) or expectedLift<=0 then
            return unavailable(q.." POSITIVE GAS MIX REQUIRED")
        end
        local tolerance=math.max(1,expectedLift*BALANCED_LIFT_MATCH_FRACTION)
        if math.abs(balloon.lift-expectedLift)>tolerance then
            return unavailable(q.." RAW LIFT DOES NOT MATCH VERIFIED GAS MIX")
        end
        local maxStrength,count,bulk,fine=0,0,0,0
        local providerOutputMaximum=0
        local rankedOutputs={}
        for _,provider in pairs(node.providers or {}) do
            count=count+1
            if provider.present~=true or provider.writable~=true then
                return unavailable(q.." PROVIDER PRESENCE / WRITE CAPABILITY UNAVAILABLE")
            end
            local strength=LiftModel.providerStrength(config,provider)
            if not finite(strength) then
                return unavailable(q.." PROVIDER GAS TYPE UNAVAILABLE")
            end
            if strength<=0 then
                return unavailable(q.." PROVIDER LIFT STRENGTH UNVERIFIED FOR "..tostring(provider.gasType):sub(1,32))
            end
            maxStrength=math.max(maxStrength,strength)
            local maximum=provider.maxTarget
            if not finite(maximum) or maximum<0 then
                return unavailable(q.." PROVIDER MAXIMUM TARGET UNAVAILABLE")
            end
            providerOutputMaximum=providerOutputMaximum+maximum*strength
            rankedOutputs[#rankedOutputs+1]={amount=maximum,strength=strength}
            if provider.controlRole=="bulk" then bulk=bulk+1
            elseif provider.controlRole=="fine" then fine=fine+1
            else return unavailable(q.." PROVIDER ROLE UNVERIFIED") end
        end
        if count~=LiftModel.steamCount(node)+1 or bulk~=LiftModel.steamCount(node) or fine~=1 then
            return unavailable(q.." EXPECTED CONFIGURED VENTS AND ONE TRIM BURNER")
        end
        table.sort(rankedOutputs,function(a,b)
            if a.strength==b.strength then return a.amount>b.amount end
            return a.strength>b.strength
        end)
        local remainingCapacity=balloon.capacity
        local capacityMaximum=0
        for _,slot in ipairs(rankedOutputs) do
            if remainingCapacity<=0 then break end
            local amount=math.min(slot.amount,remainingCapacity)
            capacityMaximum=capacityMaximum+amount*slot.strength
            remainingCapacity=remainingCapacity-amount
        end
        local maximum=math.min(capacityMaximum,providerOutputMaximum)
        capacities[q]={capacity=balloon.capacity,rawMaximum=maximum,
            providerRawMaximum=providerOutputMaximum,currentRawLift=balloon.lift,
            gasAmount=gasAmount,maxGasStrength=maxStrength}
        maxStrengthByQuadrant[q]=maxStrength
        liftSum=liftSum+balloon.lift
        if not weakest or maximum<weakest then weakest,limiting=maximum,q end
    end
    if not finite(weakest) or weakest<=0 then return unavailable("BALANCED CAPACITY LIMIT UNAVAILABLE") end
    local model={phase="READY",limitingQuadrant=limiting,
        rawPerQuadrantMaximum=weakest,rawVesselMaximum=weakest*#QUADS,
        quadrants=capacities,maxGasStrengthByQuadrant=maxStrengthByQuadrant,
        currentSupportRatio=nil,targetSupportRatio=nil,targetSupportKnown=false,targetUnreachable=false}
    local pressure=LiftModel.airPressure(vessel)
    if pressure and finite(vessel.mass) and vessel.mass>0 then
        model.currentSupportRatio=model.rawVesselMaximum*pressure/vessel.mass
        model.actualSupportRatio=liftSum*pressure/vessel.mass
    end
    local targetPressure,targetPressureError
    if finite(targetY) and type(io.airPressureAtWorldY)=="function" then
        targetPressure,targetPressureError=io:airPressureAtWorldY(targetY)
    elseif finite(targetY) and finite(vessel.altitude) and math.abs(targetY-vessel.altitude)<0.001 then
        targetPressure=pressure
    end
    if finite(targetPressure) and targetPressure>0 and finite(vessel.mass) and vessel.mass>0 then
        model.targetSupportKnown=true
        model.targetPressure=targetPressure
        model.targetSupportRatio=model.rawVesselMaximum*targetPressure/vessel.mass
        if model.targetSupportRatio<1 then
            model.phase="LIMITED"
            model.targetUnreachable=true
            model.reason="INSUFFICIENT BALANCED LIFT / TARGET UNREACHABLE: "..limiting..
                " LIMIT "..string.format("%.1f",weakest).." RAW LIFT PER QUADRANT"
        end
    elseif targetPressureError then
        model.pressureError=tostring(targetPressureError):sub(1,100)
    end
    return model
end

-- Summary: Clamp requested chamber target maps to the balanced provider bounds.
function LiftModel.capTargets(config,io,maps,model)
    if type(model)~="table" or not finite(model.rawPerQuadrantMaximum) then
        return nil,"BALANCED LIFT CAPACITY UNAVAILABLE",false
    end
    local result=LiftModel.copyMaps(maps)
    local anyLimited=false
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        local targets=result[q]
        if type(node)~="table" or type(targets)~="table" then
            return nil,q.." BALANCED TARGET MAP UNAVAILABLE",false
        end
        local floorLift,totalLift=0,0
        local entries={}
        for name,provider in pairs(node.providers or {}) do
            local amount=targets[name]
            local strength=LiftModel.providerStrength(config,provider)
            if not finite(amount) or amount<0 or amount%1~=0 or not finite(strength) or strength<=0 then
                return nil,q.." BALANCED PROVIDER TARGET / STRENGTH INVALID",false
            end
            local floor=0
            if provider.controlRole=="bulk" then
                floor=provider.minimumNonzeroTarget or provider.minTarget or 0
            elseif amount>0 then
                floor=provider.minimumNonzeroTarget or provider.minTarget or 0
            end
            if amount<floor then return nil,q.." TARGET BELOW REQUIRED PROVIDER FLOOR",false end
            floorLift=floorLift+floor*strength
            totalLift=totalLift+amount*strength
            entries[#entries+1]={name=name,amount=amount,floor=floor,strength=strength}
        end
        if floorLift>model.rawPerQuadrantMaximum+1e-7 then
            model.phase="INFEASIBLE"
            model.reason="INSUFFICIENT BALANCED LIFT / PROVIDER FLOORS EXCEED "..
                tostring(q).." LIMIT "..string.format("%.1f",model.rawPerQuadrantMaximum)
            return nil,model.reason,false
        end
        if totalLift>model.rawPerQuadrantMaximum+1e-7 then
            anyLimited=true
            local discretionary=totalLift-floorLift
            local scale=discretionary>0 and clamp(
                (model.rawPerQuadrantMaximum-floorLift)/discretionary,0,1) or 0
            for _,entry in ipairs(entries) do
                local amount=entry.floor+math.floor((entry.amount-entry.floor)*scale+1e-9)
                result[q][entry.name]=amount
            end
        end
    end
    model.capApplied=anyLimited
    model.demandLimited=anyLimited
    if anyLimited and not model.reason then
        model.reason="BALANCED RAW LIFT CAP ACTIVE: "..tostring(model.limitingQuadrant)..
            " LIMIT "..string.format("%.1f",model.rawPerQuadrantMaximum).." PER QUADRANT"
    end
    return result,nil,anyLimited
end

-- Summary: Sum the provider target amounts for each chamber.
function LiftModel.capSeededSupport(io,maps,supportRatio,config)
    local vessel=io.vessel or {}
    local pressure=LiftModel.airPressure(vessel)
    local strengths=config and config.verified_gas_lift_strengths
    if not finite(vessel.mass) or vessel.mass<=0 or not pressure or type(strengths)~="table" or
        not finite(supportRatio) or supportRatio<0 then
        return nil,"STARTUP SEED SUPPORT CAP INPUTS UNAVAILABLE"
    end
    local capped=LiftModel.copyMaps(maps)
    local limited,floorLimited=false,false
    local maximumM3PerChamber=math.huge
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        local fineTarget,fineStrength=nil,nil
        local bulkEntries,bulkFloor,bulkCurrent,bulkStrength={},0,0,nil
        for name,provider in pairs(node and node.providers or {}) do
            local amount=maps[q] and maps[q][name]
            if not finite(amount) then return nil,q.." STARTUP SUPPORT MAP INCOMPLETE" end
            if provider.controlRole=="fine" then
                fineTarget=amount
                fineStrength=LiftModel.providerStrength(config,provider)
            elseif provider.controlRole=="bulk" then
                local strength=LiftModel.providerStrength(config,provider)
                local floor=math.max(provider.minimumNonzeroTarget or provider.minTarget or 50,
                    provider.minTarget or 0)
                if not finite(strength) or strength<=0 or not finite(floor) or
                    not finite(provider.maxTarget) or amount<floor or amount>provider.maxTarget then
                    return nil,q.." STARTUP SUPPORT PROVIDER LIMITS / STRENGTH UNAVAILABLE"
                end
                if bulkStrength and math.abs(bulkStrength-strength)>1e-9 then
                    return nil,q.." STARTUP STEAM STRENGTHS DO NOT MATCH"
                end
                bulkStrength=strength;bulkFloor=bulkFloor+floor;bulkCurrent=bulkCurrent+amount
                bulkEntries[#bulkEntries+1]={name=name,amount=amount,floor=floor}
            end
        end
        if not finite(fineTarget) or not finite(fineStrength) or fineStrength<=0 or
            not finite(bulkStrength) or bulkStrength<=0 or #bulkEntries==0 then
            return nil,q.." STARTUP SUPPORT PROVIDER MAP INVALID"
        end
        local rawBudget=vessel.mass*supportRatio/(4*pressure)
        local desiredBulk=math.floor(math.max(0,rawBudget-fineTarget*fineStrength)/bulkStrength+1e-9)
        maximumM3PerChamber=math.min(maximumM3PerChamber,fineTarget+desiredBulk)
        if desiredBulk<bulkFloor then floorLimited=true end
        if bulkCurrent>desiredBulk then
            limited=true
            local extra=math.max(0,bulkCurrent-bulkFloor)
            local allowed=math.max(0,desiredBulk-bulkFloor)
            local scale=extra>0 and math.min(1,allowed/extra) or 0
            for _,entry in ipairs(bulkEntries) do
                capped[q][entry.name]=entry.floor+math.floor(math.max(0,entry.amount-entry.floor)*scale)
            end
        end
    end
    return capped,nil,{limited=limited,floorLimited=floorLimited,
        maximumM3PerChamber=maximumM3PerChamber}
end


-- Summary: Capture the fraction of total raw lift supplied by each settled chamber.
function LiftModel.captureShares(io)
    local shares,total={},0
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        local balloon=node and node.balloon
        if not balloon or balloon.liftValid~=true or not finite(balloon.lift) or balloon.lift<=0 then
            return nil
        end
        shares[q]=balloon.lift
        total=total+balloon.lift
    end
    if not finite(total) then return nil end
    for _,q in ipairs(QUADS) do shares[q]=shares[q]/total end
    return shares
end

-- Summary: Share the next altitude increment without exceeding any provider's planned step.
-- The acknowledged untrimmed maps anchor the increment, so existing trim is applied once.
function LiftModel.shareAltitudeStep(config,io,run,maps,direction)
    if not run.liftShares or direction==0 then return end
    local entries,available={},{}
    local total=math.huge
    for _,q in ipairs(QUADS) do
        entries[q]={}
        available[q]=0
        for name,provider in pairs(io.nodes[q].providers) do
            if provider.controlRole=="bulk" then
                local strength=LiftModel.providerStrength(config,provider)
                local applied=run.coarseTrimApplied and run.coarseTrimApplied[q]
                local base=run.currentTargets[q][name]-(applied and applied[name] or 0)
                local delta=maps[q][name]-base
                if not finite(strength) or strength<=0 or delta*direction<0 then return end
                entries[q][name]={base=base,delta=delta}
                available[q]=available[q]+math.abs(delta)*strength
            end
        end
        total=math.min(total,available[q]/run.liftShares[q])
    end
    for _,q in ipairs(QUADS) do
        local fraction=available[q]>0 and math.min(1,total*run.liftShares[q]/available[q]) or 0
        for name,entry in pairs(entries[q]) do
            maps[q][name]=entry.base+direction*math.floor(math.abs(entry.delta)*fraction+0.5)
        end
    end
end

return LiftModel
