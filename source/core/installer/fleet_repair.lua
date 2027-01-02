-- Section: Fleet repair | Verify published packages and queue an explicit reinstall.
local Repair={}
local STORE="/installer/local-library"
local WEB="/installer/web/"
local KEY="__amaryllisFleetRepair"
local REPAIR_SECONDS=300

-- Summary: Read a local JSON record needed for repair admission.
local function readJson(path)
    local file=fs.open(path,"r")
    if not file then return nil end
    local text=file.readAll()
    file.close()
    return textutils.unserializeJSON(text)
end

-- Summary: Require fresh core authority and stopped systems before replacing role programs.
local function admitted(id)
    local runtime=os.__amaryllisRuntime
    local now=os.clock()
    if type(runtime)~="table" or runtime.coreID~=id or runtime.running==false or
        runtime.identityValid~=true or type(runtime.publishedAt)~="number" or
        now<runtime.publishedAt or now-runtime.publishedAt>2 then
        return false,"WAIT FOR FRESH CORE STATUS"
    end
    local snapshot=runtime.snapshot or {}
    if (snapshot.assembly or {}).state=="DISASSEMBLED" then return true end
    local systems=snapshot.systemsStartup
    if type(systems)=="table" and systems.active==false and systems.phase~="STOPPING" then return true end
    return false,"STOP SYSTEMS BEFORE REPAIRING FLEET"
end

-- Summary: Refresh the local repair frame while keeping the installer service and its panel cache separate.
local function show(view,status,force)
    if not view then
        if status.headline then print(status.headline) end
        return
    end
    if multishell and multishell.amaryllisRepairScreen and view.pixels then
        local screen=multishell.amaryllisRepairScreen(view)
        if screen and view.screen~=screen then
            view.screen=screen
            view.graphics=true
        elseif not screen then
            view.screen=view.window
            view.graphics=false
        end
    end
    view:draw(status,force)
end

-- Summary: Download and verify every distinct auxiliary package object without storing payloads on core.
local function verifyWebLibrary(media,check,view)
    assert(media.webBase and media.http,"A working web release and HTTP are required")
    local seen={}
    local count,total=0,0
    for _,entry in pairs(media.entries) do
        if not seen[entry.object] then total=total+1;seen[entry.object]=true end
    end
    seen={}
    for path,entry in pairs(media.entries) do
        assert(check())
        if not seen[entry.object] then
            if view then
                show(view,{headline="Verifying web packages",note="Object "..(count+1).." of "..total,
                    fraction=count/total,reason=path,keys="Verifying"},count==0)
            end
            local file,issue=media:openWeb(entry)
            assert(file,path..": "..tostring(issue))
            file.close()
            seen[entry.object]=true
            count=count+1
        end
    end
    assert(next(seen),"Package library is empty")
end

-- Summary: Prepare a repair request bound to the current core, package catalog and registered roles.
local function prepare(id,view)
    local function check()
        if fs.exists("/installer/update/record.json") or fs.exists("/installer/web-update.json") then
            return false,"FINISH CORE UPDATE FIRST"
        end
        return admitted(id)
    end
    assert(check())
    local journal=readJson("/amaryllis-install.json")
    local source=readJson(WEB.."source.json")
    local deployment=readJson(WEB.."deployment.json")
    assert(journal and journal.role=="core" and journal.id==id and journal.pending==false,"CORE INSTALLATION IS UNAVAILABLE")
    if not source or source.releaseId~=journal.releaseId then
        error("Use Tools > Update core to install the published release first.",0)
    end
    assert(deployment and deployment.imported==true,"IMPORT FLEET ASSIGNMENTS FIRST")
    local fleet=assert(readJson("/fleet.json"),"FLEET ASSIGNMENTS UNAVAILABLE")
    local server=require("installer.server")
    local assignments,reason=server.validateFleet(fleet,id)
    assert(assignments,reason)
    local pending,roles={},{}
    for role,assignment in pairs(assignments.computers) do
        if role~="core" and role~="state" and assignment.id then
            pending[assignment.id]=role
            roles[role]=true
        end
    end
    local media=require("installer.media").new(fs,peripheral,disk,textutils,sleep,http)
    if view then view:setFleet(assignments,roles)
    else print("Checking the published auxiliary packages...") end
    verifyWebLibrary(media,check,view)
    assert(check())
    -- Recheck the catalog and pinned release after HTTP yields.
    local current=require("installer.media").new(fs,peripheral,disk,textutils,sleep,http)
    assert(current.raw==media.raw and current.webBase==media.webBase,"PACKAGE SOURCE CHANGED; RETRY REPAIR")
    if fs.exists(STORE) then fs.delete(STORE) end
    return {pending=pending,completed=0,deadline=os.clock()+REPAIR_SECONDS,authorized=check,
        readerID=(assignments.computers.state or {}).id,
        catalog=media.raw,base=media.webBase,releaseId=source.releaseId}
end

-- Summary: Draw the same installer view in Tools with a plain output fallback for older cores.
local function createView(id)
    if not term or not term.current then return nil end
    local ok,view=pcall(function()
        local Progress=assert(loadfile("/installer/progress.lua",nil,_ENV))()
        local screen=term.current()
        local progress=Progress.new(screen,os.clock,{repair=true,graphics=true,coreID=id})
        progress.window=screen
        progress.pixels=Progress.loadPixels()
        return progress
    end)
    if ok and view and view.repair then return view end
end

-- Summary: Display the final role table and wait for a key to return to Tools.
local function finish(view,status)
    if not view then
        if status.note then print(status.note) end
        if status.reason then print(status.reason) end
        return false
    end
    view.repairFinal=true
    status.keys="Key: Tools"
    show(view,status,true)
    while true do
        local timer=os.startTimer(1)
        local event,key=os.pullEventRaw()
        if event~="timer" or key~=timer then pcall(os.cancelTimer,timer) end
        if event=="key" or event=="terminate" or event=="amaryllis_tool_return" then return true end
        if event=="term_resize" or event=="timer" and key==timer then show(view,status,true) end
    end
end

-- Summary: Verify the whole library, track wireless confirmations and then wait for the state installer receipt.
local function execute(id,view,verifying)
    os[KEY]=verifying
    local job=prepare(id,view)
    job.lock=verifying
    job.progress=view
    os[KEY]=job
    local waiting={headline="Waiting for wireless computers",note="Check power and wireless modems.",reader="WAIT"}
    local last=-1
    while next(job.pending) and os.clock()<job.deadline and os[KEY]==job do
        local changed=last~=job.completed
        last=job.completed
        if view then
            -- Only the server's validated install receipt removes an ID.
            for role,row in pairs(view.rows) do
                if not job.pending[row.id] then row.state="DONE";row.reason=nil end
            end
            local current=view.status or {}
            local row=view.rows[current.targetRole]
            local status=row and row.state~="DONE" and current or waiting
            status.reader="WAIT"
            status.keys="Q cancel pending"
            show(view,status,changed)
        elseif changed then print("Wireless roles repaired: "..last) end
        local timer=os.startTimer(.5)
        local event,value=os.pullEventRaw()
        if event~="timer" or value~=timer then pcall(os.cancelTimer,timer) end
        if event=="terminate" or event=="char" and value:lower()=="q" then
            os[KEY]=nil
            return finish(view,{headline="Repair cancelled",tone="yellow",reader="SKIPPED",
                note="Completed installs are kept.",hint="No ACK means an install was not confirmed."})
        end
    end
    assert(os[KEY]==job,"FLEET REPAIR SUPERSEDED")
    -- Retire wireless authority before starting the independent wired phase.
    os[KEY]=verifying
    if view then
        view.repairFinal=true
        for role,row in pairs(view.rows) do
            if not job.pending[row.id] then row.state="DONE";row.reason=nil end
        end
    else
        print("Wireless roles repaired: "..job.completed)
        for _,role in pairs(job.pending) do print("Not confirmed: "..role) end
    end
    assert(job.authorized())
    local chunk,reason=loadfile(WEB.."update-recovery.lua",nil,_ENV)
    assert(chunk,reason)
    local recovery=chunk("library")
    local status={headline="Contacting wired state reader",reader="CONTACTING",keys="Wired update",
        note="Waiting for staging acknowledgement."}
    show(view,status,true)
    job.repairToken=tostring(id)..":"..(os.epoch and os.epoch("utc") or os.clock())..":"..math.random(1,999999999)
    local lines,outcome=recovery.pushStateUpdate(id,job,function()
        status.headline="State reader installing"
        status.note="Waiting for the installed release."
        status.reader="UPDATING"
        show(view,status,true)
    end)
    os[KEY]=nil
    local complete=not next(job.pending) and outcome=="DONE"
    return finish(view,{headline=complete and "Fleet repair complete" or "Fleet repair incomplete",
        tone=complete and "lime" or "yellow",reader=outcome=="DONE" and "REPAIRED" or outcome or "UNCONFIRMED",
        note=lines[1],hint=lines[2],reason=next(job.pending) and "No ACK: check power and wireless modem." or nil})
end

-- Summary: Confirm fleet repair, release the job on errors and restore the terminal on every exit.
function Repair.run()
    local id=os.getComputerID()
    local previous=os[KEY]
    if previous and os.clock()<previous.deadline then print("Fleet repair already running.");return end
    local ok,reason=admitted(id)
    if not ok then printError(reason);return end
    local view=createView(id)
    local verifying={deadline=math.huge}
    local success,handled=pcall(function()
        if view then
            show(view,{headline="Reinstall assigned fleet programs?",note="Verify web packages and repair wireless roles.",
                hint="The wired state reader updates last.",reason="Core stays running. Keep systems stopped.",
                keys="Y repair / N back"},true)
        else
            print("REPAIR FLEET")
            print("Verify web packages and reinstall the auxiliary computers? (y/n)")
        end
        local event,key
        repeat
            event,key=os.pullEvent()
            if event=="amaryllis_tool_return" then return true end
        until event=="char"
        if key:lower()~="y" then return true end
        previous=os[KEY]
        if previous and os.clock()<previous.deadline then error("Fleet repair already running.",0) end
        return execute(id,view,verifying)
    end)
    if not success then
        if os[KEY]==verifying or (os[KEY] and os[KEY].lock==verifying) then os[KEY]=nil end
        if view then
            success,handled=pcall(finish,view,{headline="Fleet repair stopped",tone="red",reader="NOT CONFIRMED",
                note=tostring(handled):sub(1,49),hint=tostring(handled):sub(50,98),reason=tostring(handled):sub(99,147)})
        end
    end
    if view then view:close() end
    if not success then printError(tostring(handled));return end
    return handled
end

return Repair
