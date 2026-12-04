-- Section: Flight settings | Editor definitions and published settings values.
local Settings={}

-- A small registry keeps the Settings pages and core validation in agreement.
-- Values are committed to JSON before changing any live controller reference.
local FIELDS={}
local NavigationSettings=require("avionics.navigation_settings")
local InputTuning=require("avionics.input_tuning")
local Registry=require("avionics.config_registry")
-- Settings labels for PID gains: what each term does, with its short name.
Settings.PID_LABELS={kp="Response to error (kp)",ki="Lasting-error correction (ki)",kd="Damping (kd)",
    integral_limit="Lasting-error cap (i-limit)",derivative_filter_seconds="Damping smoothing s (d-filter)"}
local function field(group,key,label,path,min,max,step,unit)
    FIELDS[#FIELDS+1]={group=group,key=key,label=label,path=path,min=min,max=max,step=step,unit=unit}
end
-- Summary: Apply the registry bounds to an editor field with no tighter limits.
local function registeredField(group,key,label,path,step,unit)
    local entry=assert(Registry.entry(table.concat(path,".")),key)
    field(group,key,label,path,entry.min,entry.max,step,unit)
end

field("GENERAL","cockpit_timeout","Cockpit timeout (s)",{"cockpit","input_stale_seconds"},.5,10,.5)
field("STRAFE SETTINGS","lateral_strength_percent","Manual strafe strength (%)",{"cockpit","lateral_strength_percent"},5,100,5)
field("STRAFE SETTINGS","lateral_offset_step_blocks","Offset per pull (blocks)",{"cockpit","lateral_offset_step_blocks"},.1,10,.1)
field("STRAFE SETTINGS","lateral_hold_delay_seconds","Hold delay (seconds)",{"cockpit","lateral_hold_delay_seconds"},.1,3,.1)
field("STRAFE SETTINGS","lateral_adjustment_blocks_per_second","Held adjustment speed (blocks/s)",{"cockpit","lateral_adjustment_blocks_per_second"},.1,10,.1)
field("STRAFE SETTINGS","lateral_selected_speed","Selected strafe max b/s",{"cockpit","lateral_selected_speed"},.1,2,.1)
field("STRAFE SETTINGS","lateral_deceleration","Strafe deceleration b/s^2",{"cockpit","lateral_deceleration"},.01,1,.01)
field("STRAFE SETTINGS","lateral_response_seconds","Strafe response delay s",{"cockpit","lateral_response_seconds"},0,10,.5)
for _,f in ipairs(NavigationSettings.fields) do
    field(f.group=="anchor" and "NAV ANCHOR" or "NAV AUTOPILOT","nav_"..f.group.."_"..f.key,
        f.label,{"navigation",f.group,f.key},f.min,f.max,f.step)
end
registeredField("PROPULSION","primary_max_rpm","Maximum primary RPM",{"thrust","primary_max_rpm"},1)
  registeredField("PROPULSION","lateral_max_rpm","Maximum lateral RPM",{"thrust","lateral_max_rpm"},1)
  field("PROP LIMITS","manual_acceleration_maximum","Forward acceleration b/s^2",{"thrust","manual_acceleration","maximum"},.01,5,.05)
  field("PROP LIMITS","manual_acceleration_minimum","Reverse acceleration b/s^2",{"thrust","manual_acceleration","minimum"},-5,-.01,.05)
  registeredField("PROP LIMITS","propulsion_slew","Throttle slew / second",{"thrust","speed_output_slew_per_second"},.05)
  registeredField("PROP LIMITS","manual_speed_hold_gain","Zero acceleration speed gain",{"thrust","manual_speed_hold_gain"},.05)
  registeredField("PROP LIMITS","maximum_yaw_rate","Maximum turn rate deg/s",{"thrust","heading_control","maximum_yaw_rate_degrees_per_second"},.5)
  field("PROP LIMITS","heading_rate_gain","Turn rate / heading error",{"thrust","heading_control","heading_rate_per_degree"},.01,10,.05)
  registeredField("PROP LIMITS","heading_output_slew","Steering slew / second",{"thrust","heading_control","output_slew_per_second"},.05)
  registeredField("PROP LIMITS","front_back_strafe_percent","Front/back strafe balance (%)",{"thrust","front_back_strafe_percent"},1)
  field("PROP LIMITS","lateral_brake_minimum_speed","Strafe brake minimum speed (b/s)",{"cockpit","lateral_brake_minimum_speed"},0,10,.1)
  for _,axis in ipairs({{"PROP SPEED PID","speed_pid"},{"PROP ACCEL PID","manual_acceleration_pid"},
      {"PROP YAW PID","heading_control","rate_pid"}}) do
      for _,gain in ipairs({{"kp",.01},{"ki",.005},{"kd",.005},
          {"integral_limit",1},{"derivative_filter_seconds",.1}}) do
          local path={"thrust",axis[2]};if axis[3] then path[#path+1]=axis[3] end;path[#path+1]=gain[1]
          local key,label=axis[2].."_"..gain[1],Settings.PID_LABELS[gain[1]]
          if gain[1]=="derivative_filter_seconds" then field(axis[1],key,label,path,.01,100,gain[2])
          else registeredField(axis[1],key,label,path,gain[2]) end
      end
  end
field("GENERAL","restart_y","Restart lock CoM Y",{"maintenance","restart_altitude_limit"},-2048,2048,1)
for _,f in ipairs(InputTuning.fields) do
 field(f.group,f.key,f.label,{"cockpit",f.key},f.min,f.max,f.step)
 FIELDS[#FIELDS].toggle=f.toggle
end
field("SEL HEADING","coarse_heading_degrees","Heading tap degrees",{"cockpit","coarse_heading_degrees"},1,90,1)
field("SEL HEADING","fine_heading_degrees","Fine heading tap degrees",{"cockpit","fine_heading_degrees"},.1,10,.1)
field("SEL HEADING","repeat_delay_seconds","Shared repeat delay s",{"cockpit","repeat_delay_seconds"},.1,2,.1)
field("SEL THROTTLE","speed_target_rate","Speed start (b/s)/s",{"cockpit","speed_selection_blocks_per_second_per_second"},.01,10,.1)
field("SEL THROTTLE","maximum_selected_speed","Max selected speed (b/s)",{"cockpit","maximum_selected_speed"},.1,100,1)
local targets={
 {"altitude_rate_slow","Altitude slow",0.1,10,0.5},{"altitude_rate_medium","Altitude medium",0.1,20,1},
 {"altitude_rate_fast","Altitude fast",0.1,50,1},{"altitude_medium_after_seconds","Medium after",1,10,0.5},
 {"altitude_fast_after_seconds","Fast after",2,30,0.5}}
for _,f in ipairs(targets) do field("INPUT ALTITUDE",f[1],f[2],{"cockpit",f[1]},f[3],f[4],f[5]) end
registeredField("ALT PID","minimum_world_y","Minimum target Y",{"altitude_control","minimum_world_y"},1)
registeredField("ALT PID","altitude_ceiling","Altitude ceiling (Y)",{"altitude_control","altitude_ceiling"},1)
-- Summary: Keep the intentional 0.01-second editor floor for derivative filters.
local function liftGain(group,axis,gain,step)
    local path={"altitude_control",axis,gain}
    local key,label=axis.."_"..gain,Settings.PID_LABELS[gain]
    if gain=="derivative_filter_seconds" then field(group,key,label,path,.01,100,step)
    else registeredField(group,key,label,path,step) end
end
for _,axis in ipairs({"altitude_pid","vertical_speed_pid"}) do
    for _,gain in ipairs({{"kp",.01},{"ki",.01},{"kd",.01},{"integral_limit",1},{"derivative_filter_seconds",.1}}) do
        liftGain(axis=="altitude_pid" and "ALT PID" or "VS PID",axis,gain[1],gain[2])
    end
end
for _,gain in ipairs({{"ki",.01},{"kd",.1},{"integral_limit",1},{"derivative_filter_seconds",.1}}) do
    liftGain("TRIM PID","trim_pid",gain[1],gain[2])
end
for _,f in ipairs({
 {"max_vertical_speed","Max vertical speed",0.1},
 {"startup_max_vertical_speed","Startup climb V/S",0.1},
 {"startup_vertical_speed_limit","Startup hard V/S limit",0.1},
 {"max_feed_fraction","Max feed fraction",0.01},
 {"hover_capture_seconds","Hover capture seconds",1},
 {"hover_max_vertical_speed","Hover max V/S",0.01},
 {"lift_balance_tolerance_fraction","Lift balance tolerance",0.01},
 {"trim_deadband_blocks","Trim deadband",0.05},
 {"trim_ceiling_per_block","Trim gain",1},
 {"trim_slew_ceiling_per_second","Trim slew",0.1},
 {"max_trim_ceiling_change","Max trim change",1}
}) do
    local path={"altitude_control",f[1]}
    if f[4]~=nil then field("LIMITS",f[1],f[2],path,f[4],f[5],f[3])
    else registeredField("LIMITS",f[1],f[2],path,f[3]) end
end
registeredField("LIMITS","level_boost_start_blocks","Large-tilt boost start (blocks)",
    {"altitude_control","level_boost_start_blocks"},0.05)
registeredField("LIMITS","level_boost_max","Large-tilt boost maximum (x)",
    {"altitude_control","level_boost_max"},1)
registeredField("LIMITS","startup_gas_target_m3_per_chamber","Initial gas target / chamber (m3)",
    {"altitude_control","startup_gas_target_m3_per_chamber"},1,"m3/chamber")
registeredField("LIMITS","launch_settle_seconds","Launch settling (seconds)",
    {"altitude_control","launch_settle_seconds"},1)
registeredField("STARTUP","startup_acceleration_seconds","Time to reach startup climb V/S (s)",
    {"altitude_control","startup_acceleration_seconds"},1)
registeredField("STARTUP","startup_braking_lookahead_seconds","Braking look-ahead (s)",
    {"altitude_control","startup_braking_lookahead_seconds"},1)
registeredField("STARTUP","ceiling_soft_start_rate","Vent soft-start rate (fraction/s)",
    {"altitude_control","ceiling_soft_start_rate"},0.0005)
registeredField("STARTUP","ceiling_rise_rate","Vent rise rate (fraction/s)",
    {"altitude_control","ceiling_rise_rate"},0.005)
registeredField("STARTUP","ceiling_fast_rate","Vent fast rate (fraction/s)",
    {"altitude_control","ceiling_fast_rate"},0.01)
registeredField("STARTUP","climb_trim_boost","Leveling boost while building lift (x)",
    {"altitude_control","climb_trim_boost"},0.5)
registeredField("STARTUP","level_damping_gain","Leveling damping (x)",
    {"altitude_control","level_damping_gain"},0.5)
registeredField("STARTUP","level_lead_seconds","Leveling look-ahead (s, 0 = measured lag)",
    {"altitude_control","level_lead_seconds"},1)
-- Settings editor definitions, exposed for the registry consistency test.
Settings.fields=FIELDS

local definitions={}
for _,definition in ipairs(FIELDS) do
    definitions[definition.key]=definitions[definition.key] or definition
end

Settings.ensure=NavigationSettings.ensure

-- Summary: Return the editor descriptor for a setting key.
function Settings.definition(key)
    return definitions[key]
end

local function readPath(c,path)
 for _,key in ipairs(path) do if type(c)~="table" then return nil end;c=c[key] end;return c
end

-- Summary: Publish a fresh settings list when its source or any displayed value changes.
-- The previous list belongs to published snapshots, so it can be reused but never mutated here.
function Settings.entries(config,previous,previousConfig)
    if previous and config==previousConfig then
        local changed=false
        for index,field in ipairs(FIELDS) do
            if previous[index].value~=readPath(config,field.path) then
                changed=true
                break
            end
        end
        if not changed then return previous end
    end
    local entries={}
    for index,field in ipairs(FIELDS) do
        entries[index]={
            group=field.group,key=field.key,label=field.label,
            min=field.min,max=field.max,step=field.step,unit=field.unit,toggle=field.toggle,
            value=readPath(config,field.path),
        }
    end
    return entries
end

-- Summary: Save a validated edit with disk merge support when the storage provides it.
function Settings.saveConfig(storage,current,candidate,changes,dependencies)
    if type(storage.saveConfigChanges)=="function" then
        return storage.saveConfigChanges("/avionics/config.json",current,changes,dependencies)
    end
    return storage.writeJson("/avionics/config.json",candidate,dependencies)
end

return Settings
