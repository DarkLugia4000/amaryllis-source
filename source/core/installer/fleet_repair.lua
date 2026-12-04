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

-- Summary: Download and verify every distinct auxiliary package object without storing payloads on core.
local function verifyWebLibrary(media,check)
    assert(media.webBase and media.http,"A working web release and HTTP are required")
    local seen={}
    for path,entry in pairs(media.entries) do
        assert(check())
        if not seen[entry.object] then
            local file,issue=media:openWeb(entry)
            assert(file,path..": "..tostring(issue))
            file.close()
            seen[entry.object]=true
        end
    end
    assert(next(seen),"Package library is empty")
end

-- Summary: Prepare a repair request bound to the current core, package catalog and registered roles.
local function prepare(id)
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
    local pending={}
    for role,assignment in pairs(assignments.computers) do
        if role~="core" and role~="state" and assignment.id then pending[assignment.id]=role end
    end
    local media=require("installer.media").new(fs,peripheral,disk,textutils,sleep,http)
    print("Checking the published auxiliary packages...")
    verifyWebLibrary(media,check)
    assert(check())
    -- Recheck the catalog and pinned release after HTTP yields.
    local current=require("installer.media").new(fs,peripheral,disk,textutils,sleep,http)
    assert(current.raw==media.raw and current.webBase==media.webBase,"PACKAGE SOURCE CHANGED; RETRY REPAIR")
    if fs.exists(STORE) then fs.delete(STORE) end
    return {pending=pending,completed=0,deadline=os.clock()+REPAIR_SECONDS,authorized=check,
        catalog=media.raw,base=media.webBase,releaseId=source.releaseId}
end

-- Summary: Offer a deliberate fleet repair and show completed wireless reinstalls and the wired reader result.
function Repair.run()
    local id=os.getComputerID()
    local previous=os[KEY]
    if previous and os.clock()<previous.deadline then print("Fleet repair already running.");return end
    local ok,reason=admitted(id)
    if not ok then printError(reason);return end
    print("REPAIR FLEET")
    print("Verify web packages and reinstall the auxiliary computers? (y/n)")
    local _,key=os.pullEvent("char")
    if key:lower()~="y" then return end
    previous=os[KEY]
    if previous and os.clock()<previous.deadline then print("Fleet repair already running.");return end
    local verifying={deadline=math.huge}
    os[KEY]=verifying
    local prepared,job=pcall(prepare,id)
    if not prepared then os[KEY]=nil;printError(tostring(job));return end
    os[KEY]=job
    print("Repair queued. Press Q to cancel pending work.")
    local last=-1
    while next(job.pending) and os.clock()<job.deadline and os[KEY]==job do
        if job.completed~=last then
            last=job.completed
            print("Wireless roles repaired: "..last)
        end
        local timer=os.startTimer(1)
        local event,value=os.pullEventRaw()
        if event=="terminate" or event=="char" and value:lower()=="q" then
            os[KEY]=nil
            pcall(os.cancelTimer,timer)
            print("Repair cancelled.")
            return
        end
        if event~="timer" or value~=timer then pcall(os.cancelTimer,timer) end
    end
    if os[KEY]==job then os[KEY]=nil end
    print("Wireless roles repaired: "..job.completed)
    for _,role in pairs(job.pending) do print("Not confirmed: "..role) end
    local allowed,why=job.authorized()
    if not allowed then print(why);return end
    -- The state reader uses the established wired updater and the same release.
    local chunk,issue=loadfile(WEB.."update-recovery.lua",nil,_ENV)
    if not chunk then printError(tostring(issue));return end
    local recovery=chunk("library")
    for _,line in ipairs(recovery.pushStateUpdate(id,job)) do print(line) end
end

return Repair
