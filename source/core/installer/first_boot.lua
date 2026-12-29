-- Section: First boot | Package installation before flight software on core's first start.
-- Importing the fleet's assignments (Setup.importFleet) writes MARKER. On the
-- next start without arguments, core's /startup.lua runs this module before the
-- console: core answers fleet registry requests, runs the package installer
-- and shows its progress full screen, with no flight software running. When
-- every computer reports its package installed, the screen counts down
-- COUNTDOWN_SECONDS, the marker is removed and core restarts into normal boot.
--
-- Keys: S opens the skip confirmation; Y there removes the marker and
-- restarts (the background installer finishes the remaining computers after
-- normal boot), N returns to the table.
--
-- Subtasks (run together until one finishes): the package installer, the
-- registry responder, and the screen with its keys and completion countdown.
local M={}

M.MARKER="/installer/first-boot.json"
-- An open core update transaction owns the next starts; first boot waits for normal boot.
M.UPDATE_RECORD="/installer/update/record.json"
M.COUNTDOWN_SECONDS=3
-- Interval between fleet registry broadcasts, in seconds.
M.REGISTRY_SECONDS=5

-- Summary: Report whether this start should run the first-boot installation.
-- True when MARKER exists and no core update transaction record is present.
function M.pending(fsApi)
    return fsApi.exists(M.MARKER) and not fsApi.exists(M.UPDATE_RECORD)
end

-- Summary: Remove MARKER so the next start is a normal boot.
function M.finish(fsApi)
    if fsApi.exists(M.MARKER) then fsApi.delete(M.MARKER) end
end

-- Summary: Copy the fleet's computer entries into a new table of {id,label}.
local function copyComputers(computers)
    local result={}
    for role,entry in pairs(computers or {}) do
        if type(entry)=="table" then result[role]={id=entry.id,label=entry.label} end
    end
    return result
end

-- Summary: Build core's network identity from its config and /fleet.json.
-- Loads /avionics/config.json and the fleet registry and returns the core IO
-- object (session, registry, modem handling). Raises when the config is invalid.
local function coreIO()
    package.path="/?.lua;/?/init.lua;"..(package.path or "")
    local Storage=require("avionics.storage")
    local IO=require("avionics.io")
    local Fleet=require("avionics.fleet")
    local config,reason=Storage.loadConfig("/avionics/config.json")
    if not config then error(reason,0) end
    local fleet=Fleet.new({coreID=os.getComputerID(),coreLabel=os.getComputerLabel()})
    return IO.new(config,{fleet=fleet})
end

-- Summary: Load a module file that returns its table.
local function loadModule(path)
    return assert(loadfile(path,nil,_ENV))()
end

-- Summary: Run the first-boot installation, then remove MARKER and restart.
-- deps (all optional, for tests): fs, os, term, rednet, parallel, keys,
-- sleep, pullEvent, startTimer, coreIO, server (the installer service module)
-- and Progress (the screen module).
-- Raises when core's identity does not match /fleet.json; the caller then
-- removes MARKER and continues with normal boot. Returns "installed" or
-- "skipped" after requesting the restart (tests replace os.reboot).
function M.run(deps)
    deps=deps or {}
    local fsApi=deps.fs or fs
    local osApi=deps.os or os
    local termApi=deps.term or term
    local rednetApi=deps.rednet or rednet
    local parallelApi=deps.parallel or parallel
    local keyCodes=deps.keys or keys
    local sleep=deps.sleep or sleep
    local pullEvent=deps.pullEvent or os.pullEventRaw
    local startTimer=deps.startTimer or os.startTimer
    local io=(deps.coreIO or coreIO)()
    if io.identityReady~=true then
        error("Core identity: "..tostring(io.identityReason or "does not match /fleet.json"),0)
    end
    local server=deps.server or loadModule("/installer/server.lua")
    local Progress=deps.Progress or loadModule("/installer/progress.lua")

    -- The installer service accepts transfers only while this registry
    -- snapshot names core and its session (server.lua activeAuthority).
    local opened,modemIssue=io:openModems()
    if not opened then print("Core network: "..tostring(modemIssue)) end
    osApi.__amaryllisFleetRegistry={coreID=io.localID,session=io.session,computers=copyComputers(io.computers)}

    local screen=termApi.native and termApi.native() or termApi.current()
    local progress=Progress.new(screen,osApi.clock,{firstBoot=true,graphics=true,coreID=io.localID})
    local stop=false
    local result
    local pending,issues={},{}
    local chambers={"FL","FR","BL","BR"}
    -- Installation must never resume an imported pause or restart checkpoint.
    for _,path in ipairs({"/avionics/data/systems-intent.json","/avionics/data/systems-restart.json"}) do
        if fsApi.exists(path) then fsApi.delete(path);assert(not fsApi.exists(path),"Cannot clear "..path) end
    end

    -- Summary: Run the package installer until the screen task finishes, restarting it after 2 s if it stops.
    local function installerTask()
        while not stop do
            local ok,issue=pcall(server.run,{progress=progress,shouldStop=function() return stop end})
            if not ok and type(osApi.__amaryllisLog)=="function" then
                pcall(osApi.__amaryllisLog,"First boot installer: "..tostring(issue),"core.first-boot")
            end
            if stop then break end
            sleep(2)
        end
    end

    -- Summary: Answer registry requests from assigned computers and broadcast the registry every REGISTRY_SECONDS.
    -- Computers waiting for their package ask core for their role binding
    -- (installer.lua sendRegistryRequest); IO:handleRegistryRequest answers
    -- assigned computers only.
    local function registryTask()
        local nextBroadcast=0
        while not stop do
            local now=osApi.clock()
            if now>=nextBroadcast then
                pcall(io.broadcastFleetRegistry,io)
                nextBroadcast=now+M.REGISTRY_SECONDS
            end
            if progress:complete() then
                if now>=(io.lastHelloAt or -100)+2 then io:sendHello() end
                for _,q in ipairs(chambers) do
                    local node=io.nodes[q]
                    local request=pending[q]
                    if io:nodeFresh(q) and (not request or request.boot~=node.boot or
                        (node.installZeroSeq~=request.seq and now-request.at>=8)) then
                        local ok,seq=io:sendSystemsStop(q,true,true)
                        if ok then
                            pending[q]={seq=seq,boot=node.boot,at=now}
                            issues[q]=nil
                        else issues[q]=tostring(seq) end
                    end
                end
            end
            local sender,message,protocol=rednetApi.receive(io.config.protocol,1)
            if sender and type(message)=="table" and message.kind=="registry_request" then
                pcall(io.handleRegistryRequest,io,sender,message,protocol)
            elseif sender and type(message)=="table" and message.kind=="lift_status" and progress:complete() then
                local accepted,why=io:processMessage(sender,message,protocol,io:nowSeconds())
                local q=message.quadrant
                local node=io.nodes[q]
                if node and sender==node.id then
                    if not accepted then issues[q]=tostring(why or "STATUS REJECTED")
                    else
                        issues[q]=nil
                        for _,fault in ipairs(node.faults or {}) do
                            if fault:find("SHUTDOWN_FAILED:",1,true) then
                                issues[q]=fault:gsub("^SHUTDOWN_FAILED:","");break
                            end
                        end
                        issues[q]=issues[q] or (node.faults or {})[1]
                    end
                end
            end
        end
    end

    -- Summary: Redraw every 0.5 s, handle S/Y/N and count down once every package is installed.
    -- The countdown starts when progress reports completion and resets if a
    -- later report undoes it. Ends with result "installed" when it reaches
    -- zero, or "skipped" after Y in the skip confirmation.
    local function screenTask()
        local countdownFrom
        local timer=startTimer(0.5)
        progress:draw(progress.status,true)
        while true do
            local event,value=pullEvent()
            local now=osApi.clock()
            if event=="timer" and value==timer then
                timer=startTimer(0.5)
            elseif event=="key" then
                if progress.prompt=="skip" then
                    if value==keyCodes.y and not progress:complete() then result="skipped";return end
                    if value==keyCodes.n then progress:setPrompt(nil) end
                elseif value==keyCodes.s and not countdownFrom and not progress:complete() then
                    progress:setPrompt("skip")
                end
            end
            local complete=progress:complete()
            if complete and progress.prompt=="skip" then progress:setPrompt(nil) end
            local waiting={}
            if complete then
                for _,q in ipairs(chambers) do
                    local r,node=pending[q],io.nodes[q]
                    if not r or node.boot~=r.boot or node.installZeroSeq~=r.seq or not io:shutdownWasApplied(q,r.seq) then
                        waiting[#waiting+1]=q
                    end
                end
            end
            progress.zeroWaiting=complete and #waiting>0 and table.concat(waiting," ") or nil
            progress.zeroReason=nil
            if progress.zeroWaiting then
                local q=waiting[1+math.floor(now/4)%#waiting]
                local r,node=pending[q],io.nodes[q]
                local why=issues[q] or (not io:nodeFresh(q) and "NO FRESH LIFT STATUS") or
                    (not r and "WAITING FOR COMMAND") or
                    ((node.lastReceivedSeq or 0)<r.seq and "WAITING FOR RECEIPT") or
                    (node.shutdownAppliedSeq==r.seq and "NO ZERO ACK: CHECK NODE VERSION") or "VERIFYING GAS AND LINKS"
                progress.zeroReason=q.." "..why
            end
            if progress.prompt~="skip" and complete and not progress.zeroWaiting then
                countdownFrom=countdownFrom or now
                local remaining=M.COUNTDOWN_SECONDS-(now-countdownFrom)
                if remaining<=0 then result="installed";return end
                progress:setCountdown(remaining)
            elseif countdownFrom then
                countdownFrom=nil
                progress:setCountdown(nil)
            end
            -- A key repaints at once; other events follow the 0.5 s pace.
            progress:draw(progress.status,event=="key")
        end
    end

    parallelApi.waitForAny(screenTask,installerTask,registryTask)
    stop=true
    progress:close()
    M.finish(fsApi)
    if termApi.setBackgroundColor then termApi.setBackgroundColor(32768) end
    if termApi.clear then termApi.clear() end
    if termApi.setCursorPos then termApi.setCursorPos(1,1) end
    print(result=="installed" and "Every package installed. Restarting into normal boot." or
        "First boot installation skipped. Restarting into normal boot.")
    osApi.reboot()
    return result
end

return M
