-- Section: Navigation configuration | Defaults, editable fields and numeric bounds.
-- Shared defaults and bounds for the navigation UI, persistence and controllers.
-- These defaults are the only shipped values: config.json carries no navigation
-- section, and N.ensure fills every missing value from here. A ship's saved
-- config keeps its own values through updates.
local N={fields={}}
local function field(group,key,label,default,min,max,step)
    N.fields[#N.fields+1]={group=group,key=key,label=label,default=default,min=min,max=max,step=step}
end
field("anchor","position_gain","Position correction gain",.15,.01,2,.05)
field("anchor","maximum_speed","Maximum return speed b/s",.5,.1,8,.1)
field("anchor","velocity_kp","Velocity proportional gain",.05,.01,2,.05)
field("anchor","output_slew","Thrust slew / second",.25,.01,1,.05)
field("anchor","position_tolerance","Position tolerance blocks",.5,.1,5,.1)
field("anchor","speed_tolerance","Settled speed b/s",.2,.01,.5,.01)
field("anchor","brake_stop_bps","Brake release speed b/s",2,0,8,.1)
field("anchor","brake_rearm_bps","Brake re-arm speed b/s",3,0,10,.1)
field("anchor","settle_seconds","Settling seconds",2,1,30,1)
field("autopilot","cross_gain","Route correction gain",.5,.01,1,.05)
field("autopilot","maximum_cross_speed","Maximum sideways speed b/s",1.5,.1,5,.1)
field("autopilot","velocity_gain","Sideways velocity gain",.8,.01,2,.05)
field("autopilot","output_slew","Lateral slew / second",.5,.01,1,.05)
field("autopilot","speed_ramp","Cruise acceleration b/s^2",.5,.01,2,.1)
field("autopilot","arrival_radius","Anchor handoff distance blocks",12,2,40,1)
field("autopilot","capture_position_tolerance","Capture deviation blocks",2.5,.1,5,.1)
field("autopilot","capture_speed_tolerance","Capture sideways speed b/s",.4,.02,.5,.02)
field("autopilot","capture_settle_seconds","Capture settling seconds",3,1,15,1)
field("autopilot","drift_heading_rate","Heading bias rate deg/s",.1,.01,.25,.01)
field("autopilot","drift_heading_limit","Heading bias limit degrees",2,0,5,.1)
field("autopilot","drift_observation_seconds","Drift qualification seconds",8,2,30,1)
field("autopilot","drift_minimum_speed","Drift learning minimum b/s",1,.1,5,.1)
-- Course guidance (guidance_model 2, route_guidance.lua). Turn and timing values
-- follow recorded Amaryllis behaviour: about 1 deg/s at full yaw demand.
field("autopilot","guidance_model","Route guidance (1 legacy, 2 course)",2,1,2,1)
field("autopilot","lookahead_seconds","Look-ahead seconds of travel",10,4,30,.5)
field("autopilot","lookahead_min_blocks","Minimum look-ahead blocks",40,10,200,5)
field("autopilot","lookahead_max_blocks","Maximum look-ahead blocks",250,50,1000,10)
field("autopilot","intercept_limit_deg","Route intercept limit deg",30,5,60,1)
field("autopilot","predict_seconds","Steering prediction s",10,0,20,.5)
field("autopilot","align_tolerance_deg","Alignment tolerance deg",4,1,15,.5)
field("autopilot","realign_heading_deg","Realign heading error deg",60,20,120,5)
field("autopilot","turn_rate_deg_s","Planned turn rate deg/s",.6,.2,2,.05)
field("autopilot","pivot_angle_deg","Pivot above turn angle deg",90,30,150,5)
field("autopilot","crawl_speed","Tracking crawl speed b/s",1,.2,3,.1)
field("autopilot","glide_deceleration","Approach glide deceleration b/s^2",.75,.1,1.2,.05)
field("autopilot","final_approach_speed","Final approach speed b/s",1,.3,3,.1)
field("autopilot","glide_response_seconds","Glide response allowance s",8,0,20,.5)
field("autopilot","quality_heading_deg","Full-speed heading error deg",10,1,30,.5)
field("autopilot","quality_heading_limit_deg","Crawl heading error deg",45,5,90,1)
field("autopilot","quality_offset_blocks","Full-speed offset blocks",20,1,100,1)
field("autopilot","quality_offset_limit_blocks","Crawl offset blocks",60,5,300,5)
field("autopilot","resume_seconds","Resume tracking after gap s",6,0,30,1)
field("autopilot","speed_lead","Speed request lead b/s",1,.1,3,.1)
field("autopilot","lateral_trim_gain","Lateral drift trim per b/s per s",.03,0,.2,.005)
field("autopilot","final_hold_speed","Final approach below b/s",6,2,15,.5)
field("autopilot","final_lateral_seconds","Final lateral closing s",20,5,120,1)
field("autopilot","final_lateral_speed","Final lateral max b/s",.5,.1,1.4,.05)
-- Section: Navigation configuration | Defaults, editable fields and numeric bounds.
-- Summary: Validate and populate supported navigation configuration defaults.
function N.ensure(config)
    if config.navigation==nil then config.navigation={} end
    if type(config.navigation)~="table" then return false,"navigation must be an object" end
    for _,f in ipairs(N.fields) do
        local root=config.navigation
        if root[f.group]==nil then root[f.group]={} end
        if type(root[f.group])~="table" then return false,"navigation."..f.group.." must be an object" end
        local values=root[f.group]
        if values[f.key]==nil then values[f.key]=f.default end
        local v=values[f.key]
        if type(v)~="number" or v~=v or v<f.min or v>f.max then
            return false,"navigation."..f.group.."."..f.key.." is out of range"
        end
    end
    local ap=config.navigation.autopilot
    if ap.guidance_model%1~=0 then return false,"navigation.autopilot.guidance_model must be 1 or 2" end
    if ap.lookahead_max_blocks<ap.lookahead_min_blocks then return false,"navigation.autopilot.lookahead_max_blocks is below the minimum" end
    if ap.quality_heading_limit_deg<=ap.quality_heading_deg then return false,"navigation.autopilot.quality_heading_limit_deg must exceed quality_heading_deg" end
    if ap.quality_offset_limit_blocks<=ap.quality_offset_blocks then return false,"navigation.autopilot.quality_offset_limit_blocks must exceed quality_offset_blocks" end
    return true
end
function N.values(config,group)
    local ok,reason=N.ensure(config);assert(ok,reason)
    return config.navigation[group]
end
return N
