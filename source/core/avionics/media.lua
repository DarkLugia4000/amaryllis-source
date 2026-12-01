-- Section: Removable media | Purpose-based drive selection and pinned-media checks.
-- Labels identify fresh disks; existing content identifies previously used disks.
local Media={}
local labels={['amaryllis-debug']='debug',['amaryllis-waypoints']='destinations',
    ['amaryllis-destinations']='destinations',['amaryllis-update']='update'}
local titles={debug='DEBUG',destinations='DESTINATION'}

-- Summary: Classify one mounted disk from reserved labels and known content.
-- Reads root markers only. Conflicting purposes remain ineligible for either
-- writer, and installer media is never reused for destinations or recordings.
-- Update disks (label amaryllis-update or an amaryllis-update folder, written
-- by core's update transaction in update-recovery.lua) classify as 'update',
-- which neither writer selects.
function Media.purpose(api,mount)
    local f,d=api.fs,api.disk
    for _,marker in ipairs({'release.json','setup.lua','deployment.json'}) do
        if f.exists(f.combine(mount.path,marker)) then return 'installer' end
    end
    local label
    if type(d.getLabel)=='function' then
        local ok,value=pcall(d.getLabel,mount.name)
        if ok and type(value)=='string' then label=labels[value:lower()] end
    end
    local destination=f.combine(mount.path,'amaryllis-destinations.json')
    local waypoints=f.exists(destination) or f.exists(destination..'.bak')
    local debug=f.exists(f.combine(mount.path,'amaryllis-logs'))
    local update=f.exists(f.combine(mount.path,'amaryllis-update'))
    -- Update content beside debug or waypoint content, or under another purpose's label.
    if (update and (waypoints or debug or (label and label~='update'))) or
        (label=='update' and (waypoints or debug)) then return 'conflict' end
    if update then return 'update' end
    -- Retain compatibility with an existing single disk used for both features.
    if waypoints and debug and not label then return 'shared' end
    if (waypoints and label=='debug') or
        (debug and label=='destinations') then return 'conflict' end
    return label or (waypoints and 'destinations') or (debug and 'debug') or 'unassigned'
end

-- Summary: Select one purpose disk, falling back to one unassigned disk.
-- Reads all attached mounts without relying on drive order or mount numbering.
-- Existing purpose media takes priority over unassigned disks. Ambiguous choices
-- fail before writing. During recording, expected pins drive, mount and disk ID;
-- unrelated insertions cannot redirect the run or make its original disk ambiguous.
function Media.select(api,purpose,expected)
    local p,d=api.peripheral,api.disk
    local title=assert(titles[purpose],'UNKNOWN MEDIA PURPOSE')
    if not p or type(p.getNames)~='function' or not d or type(d.getMountPath)~='function' then
        return nil,title..' DISK DRIVE UNAVAILABLE'
    end
    local assigned,unassigned={},{}
    for _,name in ipairs(p.getNames()) do
        local ok,path=pcall(d.getMountPath,name)
        if ok and type(path)=='string' then
            local mount={name=name,path=path,id=type(d.getID)=='function' and d.getID(name) or nil}
            if expected then
                if mount.name==expected.name and mount.path==expected.path and mount.id==expected.id then
                    local kind=Media.purpose(api,mount)
                    if kind==purpose or kind=='shared' or kind=='unassigned' then return mount end
                    return nil,title..' DISK PURPOSE CHANGED'
                end
            else
                local kind=Media.purpose(api,mount)
                if kind==purpose or kind=='shared' then assigned[#assigned+1]=mount
                elseif kind=='unassigned' then unassigned[#unassigned+1]=mount end
            end
        end
    end
    if expected then return nil,title..' DISK REMOVED OR REPLACED' end
    local candidates=#assigned>0 and assigned or unassigned
    if #candidates==1 then return candidates[1] end
    if #assigned>1 then return nil,'MULTIPLE '..title..' DISKS; LEAVE ONE '..title..' DISK INSERTED' end
    if #candidates>1 then return nil,'MULTIPLE '..title..' DISKS; LABEL ONE amaryllis-'..
        (purpose=='debug' and 'debug' or 'waypoints') end
    return nil,'INSERT A '..title..' DISK'
end
-- Summary: Give an unlabelled, identified disk its purpose name after successful use.
-- Revalidates the pinned disk before naming. Preserves custom labels and shared
-- legacy media. Missing label APIs or failed renames return false; valid content
-- still identifies the disk, so naming failure never rolls back saved user data.
function Media.autoLabel(api,mount,purpose)
    local d=api.disk
    if not mount or not d or type(d.getLabel)~='function' or type(d.setLabel)~='function' then return false end
    local current=Media.select(api,purpose,mount)
    if not current or Media.purpose(api,current)=='shared' then return false end
    local ok,label=pcall(d.getLabel,current.name)
    if not ok or (label~=nil and label~='') then return false end
    local name=purpose=='debug' and 'amaryllis-debug' or 'amaryllis-waypoints'
    return pcall(d.setLabel,current.name,name)
end
return Media
