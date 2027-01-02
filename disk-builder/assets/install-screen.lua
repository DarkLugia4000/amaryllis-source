-- Section: Installation progress | Per-role package state drawn in pixels or text.
-- Core's package installer reports each step through Progress:update. This
-- module keeps one row per package role (state, last contact, send percent),
-- builds a shared screen model from those rows and draws it.
--
-- Renderers:
--   pixels: CC: Graphics mode 1 on a terminal that offers setGraphicsMode and
--           drawPixels, laid out on a 306 x 171 logical canvas (core's 51 x 19
--           terminal) with the navigator's 5 x 7 font, scaled by whole steps.
--           It lives in the separate web-only file PIXELS_PATH (see
--           Progress.loadPixels), so floppy installs carry only the text renderer.
--   text:   the same content in characters on any terminal, including the
--           installer's multishell tab and terminals without CC: Graphics.
--
-- First boot (options.firstBoot) adds the elapsed-time note, the S skip key,
-- the skip confirmation and the restart countdown. The controller in
-- /installer/first_boot.lua owns those keys and the restart; this module only
-- draws what the controller sets with setPrompt and setCountdown.
local Progress={}
Progress.__index=Progress

-- Section: Shared model | Row states, silence detection and screen content.

-- Seconds a waiting computer stays silent, while the installer is idle, before
-- its row reads NO REPLY. Computers send a hello every 3 s, so ten missed
-- hellos with nothing else in progress means the computer is not reaching core.
Progress.NO_REPLY_SECONDS=30

local titles={
    navigator="Bridge navigator",
    ["heading-left"]="Left heading display",
    ["heading-right"]="Right heading display",
    ["heading-main"]="Main heading display",
    chamber_fl="Front-left lift chamber",
    chamber_fr="Front-right lift chamber",
    chamber_bl="Rear-left lift chamber",
    chamber_br="Rear-right lift chamber",
    primary_l="Left primary controller",
    primary_r="Right primary controller",
    ["thrust-lb"]="Front-left thrust",
    ["thrust-rb"]="Front-right thrust",
    ["thrust-ls"]="Rear-left thrust",
    ["thrust-rs"]="Rear-right thrust",
}
-- Installer service states that are not about one computer's package.
local serviceLabels={
    starting="Starting installer",
    waiting_for_modem="Opening wireless modem",
    no_modem="No wireless modem; retrying",
    configuration_error="Installer configuration error",
    fleet_registry_error="Fleet registration error",
    rejected_hello="Computer identity rejected",
    bundle_error="Package could not be prepared",
    paused="Installer paused; flight workers continue",
    waiting_for_media="Insert matching installer disk",
}
local serviceFaults={
    configuration_error=true,
    fleet_registry_error=true,
    rejected_hello=true,
    bundle_error=true,
    no_modem=true,
}
-- Row state shown for each installer state reported against a computer.
local rowStates={
    checking="CHECK",
    offered="OFFER",
    transferring="SEND",
    committing="VERIFY",
    installed="DONE",
    current="DONE",
    transfer_failed="FAULT",
    bundle_error="FAULT",
}
-- Installer states during which the service is working on one computer. Other
-- computers' hellos go unanswered meanwhile, so silence is only judged outside them.
local busyStates={checking=true,offered=true,transferring=true,committing=true}

-- Summary: Replace control characters so a value draws on one line.
local function clean(value)
    return (tostring(value or ""):gsub("[%c]"," "))
end
-- Summary: Report whether a value is an ordinary finite number.
local function finite(value)
    return type(value)=="number" and value==value and value~=math.huge and value~=-math.huge
end
-- Summary: Format whole seconds as m:ss (or h:mm:ss past one hour).
local function clock(seconds)
    seconds=math.max(0,math.floor(seconds or 0))
    local hours=math.floor(seconds/3600)
    local minutes=math.floor(seconds/60)%60
    local rest=seconds%60
    if hours>0 then return string.format("%d:%02d:%02d",hours,minutes,rest) end
    return string.format("%d:%02d",minutes,rest)
end
Progress.clock=clock

-- Summary: Create the progress view for one screen.
-- Inputs: screen (terminal object), now (clock function in seconds) and
-- options {firstBoot=boolean, repair=boolean, graphics=boolean, coreID=number}. graphics is
-- only a request: pixels are used when the pixel file is installed, the screen
-- offers setGraphicsMode and drawPixels, and it holds the 306 x 171 canvas.
-- Starts with no rows; setFleet supplies them.
function Progress.new(screen,now,options)
    options=options or {}
    local started=now()
    local self=setmetatable({
        screen=screen,
        now=now,
        rows={},
        order={},
        lastDraw=-math.huge,
        startedAt=started,
        idleSince=started,
        firstBoot=options.firstBoot==true,
        repair=options.repair==true,
        coreID=options.coreID,
        status={},
    },Progress)
    self.graphics=options.graphics==true and Progress.loadPixels() and
        type(screen.setGraphicsMode)=="function" and type(screen.drawPixels)=="function"
    return self
end

-- Summary: Set the expected package roles from the fleet registry.
-- Reads fleet.computers for each role in roleFiles. A row keeps its state,
-- last contact and percent while its ID and label are unchanged; a new or
-- reassigned role starts as WAIT, or NO ID when the registry has no ID for it.
-- Rows sort by computer ID, rows without an ID last.
function Progress:setFleet(fleet,roleFiles)
    local rows,order={},{}
    local computers=fleet and fleet.computers or {}
    local reader=computers.state
    self.stateReaderID=type(reader)=="table" and reader.id or nil
    for role in pairs(roleFiles) do
        local entry=type(computers[role])=="table" and computers[role] or {}
        local id=finite(entry.id) and entry.id>=0 and entry.id%1==0 and entry.id or nil
        local old=self.rows[role]
        if old and old.id==id and old.label==entry.label then
            rows[role]=old
        else
            rows[role]={id=id,label=entry.label,role=role,state=id and "WAIT" or "NO ID"}
        end
        order[#order+1]=role
    end
    table.sort(order,function(a,b)
        local first,second=rows[a].id,rows[b].id
        if first==second then return a<b end
        if first==nil then return false elseif second==nil then return true end
        return first<second
    end)
    self.rows,self.order=rows,order
end

-- Summary: Apply one installer status report to the rows.
-- A report naming a row's computer sets its state from rowStates, records the
-- time as its last contact and, while sending, its percent of bytes sent. A new
-- core session returns every row to WAIT. Busy states clear idleSince; the first
-- report after them sets it, which starts the NO REPLY timer for silent rows.
function Progress:update(status)
    local now=self.now()
    if status.coreSession and self.coreSession and status.coreSession~=self.coreSession then
        for _,row in pairs(self.rows) do
            row.state=row.id and "WAIT" or "NO ID"
            row.reason=nil
            row.percent=nil
        end
    end
    self.coreSession=status.coreSession or self.coreSession
    local row=self.rows[status.targetRole]
    if row and row.id~=nil and row.id==status.targetID then
        local state=rowStates[status.state]
        if state then
            row.state=state
            row.lastSeen=now
            row.reason=state=="FAULT" and clean(status.lastError) or nil
        end
        if state=="SEND" then
            local total=finite(status.bytesTotal) and status.bytesTotal or 0
            local sent=finite(status.bytesSent) and status.bytesSent or 0
            row.percent=total>0 and math.floor(math.max(0,math.min(1,sent/total))*100) or 0
        end
        if (status.state=="paused" or status.state=="waiting_for_media") and row.state~="DONE" then
            row.state="WAIT"
            row.reason=nil
        end
    end
    if busyStates[status.state] then
        self.idleSince=nil
    elseif not self.idleSince then
        self.idleSince=now
    end
    if status.requestID~=self.requestID then
        self.requestID=status.requestID
        self.retryBase=status.retries or 0
    end
    self.status=status
end

-- Summary: Show or clear the first-boot skip confirmation.
-- kind is "skip" to show it or nil to clear it; the next draw repaints.
function Progress:setPrompt(kind)
    self.prompt=kind
    self.signature=nil
end
-- Summary: Show the seconds left before the first-boot restart, or clear it with nil.
function Progress:setCountdown(seconds)
    self.countdown=seconds
    self.signature=nil
end

-- Summary: Return the row state to display, with NO REPLY for silent waiting rows.
-- A WAIT row reads NO REPLY when the installer has been idle for at least
-- NO_REPLY_SECONDS and the computer's last contact (or the screen start when it
-- has none) is at least that old.
function Progress:shownState(row,now)
    if self.repair and self.repairFinal and row.state~="DONE" and row.state~="FAULT" then
        return "NO REPLY"
    end
    if row.state~="WAIT" or not self.idleSince then return row.state end
    local limit=Progress.NO_REPLY_SECONDS
    if now-self.idleSince<limit then return row.state end
    if now-(row.lastSeen or self.startedAt)<limit then return row.state end
    return "NO REPLY"
end

-- Summary: List the rows whose package is not yet DONE, in table order.
function Progress:unfinished()
    local now=self.now()
    local list={}
    for _,role in ipairs(self.order) do
        local row=self.rows[role]
        if row.state~="DONE" then
            list[#list+1]={row=row,state=self:shownState(row,now)}
        end
    end
    return list
end

-- Summary: Report whether every package row is DONE and the service is idle without a fault.
function Progress:complete(status)
    status=status or self.status or {}
    if self.repair and (not self.repairFinal or status.reader~="REPAIRED") then return false end
    if #self.order==0 and not self.repair then return false end
    for _,role in ipairs(self.order) do
        if self.rows[role].state~="DONE" then return false end
    end
    if busyStates[status.state] or serviceFaults[status.state] then return false end
    if status.state=="checking" or status.state=="paused" or status.state=="no_modem" or
        status.state=="waiting_for_modem" or status.state=="waiting_for_media" then
        return false
    end
    return true
end

-- Summary: Build the content both renderers draw.
-- Reads the rows, the latest status, the prompt and the countdown. Produces
-- counts, the elapsed time, the per-row display states, up to four detail
-- lines ({text,tone,right,rightTone}), the transfer fraction for the bar, the
-- footer and the skip prompt's unfinished list. Tones are colour names shared
-- by both palettes.
function Progress:model(status)
    status=status or self.status or {}
    local now=self.now()
    local model={
        rows={},
        detail={},
        elapsed=clock(now-self.startedAt),
        firstBoot=self.firstBoot,
        coreID=self.coreID,
        prompt=self.prompt,
    }
    local installed,sending,waiting,faults,missing=0,0,0,0,0
    local firstFault,firstSilent
    for _,role in ipairs(self.order) do
        local row=self.rows[role]
        local shown=self:shownState(row,now)
        model.rows[#model.rows+1]={row=row,state=shown,repair=self.repair}
        if shown=="DONE" then
            installed=installed+1
        elseif shown=="FAULT" then
            faults=faults+1
            firstFault=firstFault or row
        elseif shown=="NO ID" then
            missing=missing+1
        elseif shown=="NO REPLY" then
            waiting=waiting+1
            firstSilent=firstSilent or row
        elseif shown=="WAIT" then
            waiting=waiting+1
        else
            sending=sending+1
        end
    end
    model.installed,model.total=installed,#self.order
    model.sending,model.waiting,model.faults=sending,waiting,faults
    model.complete=self:complete(status)
    local detail=model.detail
    local current=self.rows[status.targetRole]
    local busy=busyStates[status.state] and current and current.id==status.targetID
    if self.repair and status.headline then
        detail[1]={text=clean(status.headline),tone=status.tone or "cyan"}
        detail[2]={text=clean(status.note),tone="white"}
        detail[3]={text=clean(status.hint),tone="lightGray"}
        detail[4]={text=clean(status.reason),tone="yellow"}
        model.fraction=status.fraction
    elseif model.complete then
        -- Every package is in: name the result and, on first boot, the restart.
        detail[1]={text="All "..installed.." packages installed",tone="lime"}
        if self.firstBoot and self.zeroWaiting then
            detail[1]={text=clean(self.zeroReason or "Checking chambers"),tone="white"}
            detail[2]={text="Zeroing lift: "..self.zeroWaiting,tone="yellow"}
        elseif self.firstBoot and self.countdown then
            detail[2]={text="Restarting into normal boot in "..math.max(0,math.ceil(self.countdown)),tone="white"}
        else
            detail[2]={text="Package setup complete. Verify hardware before flight.",tone="lime"}
        end
    elseif busy then
        -- One computer is being served: its identity, file and byte progress.
        detail[1]={text="#"..current.id.."  "..current.role,tone="yellow",right=titles[current.role] or "",rightTone="lightGray"}
        local file=clean(status.currentPath):match("([^/]+)$") or ""
        if status.state=="checking" then
            detail[2]={text="Checking package files",tone="white"}
        elseif status.state=="offered" then
            detail[2]={text="Waiting for computer to accept",tone="white"}
        elseif status.state=="committing" then
            detail[2]={text="Verifying and committing package",tone="white"}
        else
            detail[2]={text=string.format("File %d/%d  %s",status.fileIndex or 0,status.filesTotal or 0,file),tone="white"}
        end
        if status.state=="transferring" or status.state=="committing" then
            local total=finite(status.bytesTotal) and math.max(0,status.bytesTotal) or 0
            local sent=finite(status.bytesSent) and math.max(0,math.min(total,status.bytesSent)) or 0
            if status.state=="committing" then sent=total end
            model.fraction=total>0 and sent/total or 0
            local retries=math.max(0,(status.retries or 0)-(self.retryBase or 0))
            detail[4]={
                text=string.format("%.1f / %.1f KiB   Retries %d",sent/1024,total/1024,retries),
                tone="white",
                right=math.floor(model.fraction*100).."%",
                rightTone="cyan",
            }
        end
    elseif serviceLabels[status.state] then
        -- The service itself is waiting or failed: its state and reported reason.
        local tone=serviceFaults[status.state] and "red" or "yellow"
        detail[1]={text=serviceLabels[status.state],tone=tone}
        if clean(status.lastError)~="" then detail[2]={text=clean(status.lastError),tone=tone} end
    elseif firstSilent then
        -- Nothing in progress and a computer has stopped answering: name it.
        detail[1]={text="#"..firstSilent.id.."  "..firstSilent.role,tone="orange",right=titles[firstSilent.role] or "",rightTone="lightGray"}
        detail[2]={text="No reply for "..clock(now-(firstSilent.lastSeen or self.startedAt)),tone="orange"}
        detail[3]={text="Check its power and modem",tone="lightGray"}
    elseif missing>0 then
        detail[1]={text=missing.." roles need IDs: import disk assignments on core",tone="yellow"}
    else
        detail[1]={text="Waiting for computers",tone="lightGray"}
    end
    if firstFault and not detail[4] then
        detail[4]={text="#"..firstFault.id.." "..firstFault.role..": "..(firstFault.reason or "transfer failed"),tone="red"}
    end
    if self.firstBoot and not model.complete then
        model.footer={text="S skip to normal boot",tone="lightGray"}
    end
    if self.stateReaderID~=nil then
        model.stateLine={text="State "..self.stateReaderID..": check wired link",tone="lightGray"}
    else
        model.stateLine={text="State reader: register from disk",tone="yellow"}
    end
    if self.repair then
        -- The meter counts wireless commits. The wired reader has its own
        -- result and may still be rebooting when all 14 segments are green.
        model.footer={text=status.keys or "Q cancel pending",tone="white"}
        model.stateLine={text="State "..tostring(self.stateReaderID or "?")..": "..(status.reader or "WAIT"),
            tone=status.reader=="REPAIRED" and "lime" or status.reader=="FAILED" and "red" or "yellow"}
    end
    if self.prompt=="skip" then
        model.unfinished=self:unfinished()
    end
    return model
end

-- Section: Text renderer | The screen model in characters on any terminal.

local textColors={
    white=1,
    orange=2,
    yellow=16,
    lime=32,
    gray=128,
    lightGray=256,
    cyan=512,
    red=16384,
    black=32768,
}
local stateTones={
    DONE="lime",
    WAIT="lightGray",
    ["NO ID"]="yellow",
    FAULT="red",
    ["NO REPLY"]="orange",
}

-- Summary: Return the colour name for a displayed row state.
local function stateTone(state)
    return stateTones[state] or "yellow"
end
-- Summary: Return the row's state label, with its percent while sending.
local function stateLabel(entry)
    if entry.repair then
        if entry.state=="FAULT" then return "FAILED" end
        if entry.state=="NO REPLY" then return "NO ACK" end
    end
    if entry.state=="SEND" and entry.row.percent then return entry.row.percent.."%" end
    return entry.state
end

-- Summary: Lay out the screen model as text lines and table cells for width x height.
-- Produces {lines,tones,cells,...}: lines[y] is the text of row y, tones[y] its
-- colour name and cells the computer table entries ({x,y,label,state,width,tone}).
-- Two table columns from 46 characters wide; when the table rows do not fit,
-- the table pages every 8 s. The skip prompt replaces the detail and table rows.
function Progress:frame(status,width,height)
    local model=self:model(status)
    local lines,tones,rights={},{},{}
    local cells={}
    -- Summary: Store one bounded text row with its colour and optional right-hand text.
    local function line(y,text,tone,right,rightTone)
        if y<1 or y>height then return end
        lines[y]=clean(text):sub(1,width)
        tones[y]=tone
        if right and right~="" then rights[y]={text=clean(right),tone=rightTone or "white"} end
    end
    local title=self.repair and "AMARYLLIS / FLEET REPAIR" or self.firstBoot and "AMARYLLIS / FIRST BOOT INSTALLATION" or "AMARYLLIS / PACKAGE INSTALLER"
    line(1,title,"cyan",self.coreID and ("core "..self.coreID) or nil,"lightGray")
    if self.repair and model.total==0 then
        line(2,"Wireless computers and wired state reader","white")
    else
        line(2,string.format(self.repair and "Repaired %d/%d  Sending %d  Waiting %d  Failed %d" or "Installed %d/%d   Sending %d   Waiting %d   Faults %d",
            model.installed,model.total,model.sending,model.waiting,model.faults),"white")
    end
    line(3,"Elapsed "..model.elapsed..(self.firstBoot and not model.complete and "   Flight software starts when done" or ""),"lightGray")
    -- Rows 1-3 header, 4 detail lines, 1 table heading, 2 footer lines: 10 fixed.
    -- Up to two blank separators fit on taller screens.
    local gaps=math.max(0,math.min(2,height-17))
    local y=4+(gaps>=1 and 1 or 0)
    if model.prompt=="skip" then
        line(y,"SKIP TO NORMAL BOOT?","yellow")
        line(y+2,"Flight software starts now. These keep","white")
        line(y+3,"installing in the background:","white")
        local listY=y+4
        local shown=0
        local room=math.max(0,height-2-listY)
        for index,entry in ipairs(model.unfinished or {}) do
            if shown>=room-1 and index<#model.unfinished then
                line(listY+shown,"  +"..(#model.unfinished-shown).." more","lightGray")
                shown=shown+1
                break
            end
            line(listY+shown,"  #"..tostring(entry.row.id or "?").." "..entry.row.role,"white",stateLabel(entry),stateTone(entry.state))
            shown=shown+1
        end
        line(height-1,"Y skip and restart     N keep waiting","white")
        return {lines=lines,tones=tones,rights=rights,cells=cells,model=model,complete=model.complete}
    end
    for index=1,4 do
        local entry=model.detail[index]
        if index==3 and model.fraction then
            -- The third detail row holds the transfer bar while bytes are moving.
            local bar=math.max(1,width-7)
            local filled=math.floor(bar*model.fraction)
            line(y+index-1,"["..string.rep("#",filled)..string.rep(".",bar-filled).."]","cyan")
        elseif entry then
            line(y+index-1,entry.text,entry.tone,entry.right,entry.rightTone)
        end
    end
    local tableTop=y+4+(gaps>=2 and 1 or 0)
    local cols=width>=46 and 2 or 1
    local rowsPerColumn=math.max(0,height-2-tableTop)
    local capacity=rowsPerColumn*cols
    local start=1
    if capacity>0 and #model.rows>capacity then
        start=(math.floor(self.now()/8)%math.ceil(#model.rows/capacity))*capacity+1
        line(tableTop,"COMPUTERS / PAGE "..math.ceil(start/capacity).." (rotates every 8s)","cyan")
    else
        line(tableTop,"COMPUTERS","cyan")
    end
    local cellWidth=math.floor(width/cols)
    for index=start,math.min(#model.rows,start+capacity-1) do
        local n=index-start
        local column=math.floor(n/math.max(1,rowsPerColumn))
        local entry=model.rows[index]
        local label=stateLabel(entry)
        local prefix=((entry.row.id and ("#"..entry.row.id) or "#?").." "..entry.row.role):sub(1,math.max(1,cellWidth-#label-2))
        cells[#cells+1]={
            x=column*cellWidth+1,
            y=tableTop+1+(n%math.max(1,rowsPerColumn)),
            label=prefix,
            state=label,
            width=cellWidth-1,
            tone=stateTone(entry.state),
        }
    end
    line(height-1,model.stateLine.text,model.stateLine.tone)
    if model.footer then line(height,model.footer.text,model.footer.tone) end
    return {lines=lines,tones=tones,rights=rights,cells=cells,model=model,complete=model.complete}
end

-- Summary: Paint a text frame on the screen, skipping repaint when nothing changed.
function Progress:drawText(status,force)
    local screen=self.screen
    local width,height=screen.getSize()
    local frame=self:frame(status,width,height)
    local parts={tostring(width),tostring(height)}
    for y=1,height do
        local right=frame.rights[y]
        parts[#parts+1]=(frame.lines[y] or "")..":"..(frame.tones[y] or "")..":"..(right and right.text or "")
    end
    for _,cell in ipairs(frame.cells) do parts[#parts+1]=cell.label..cell.state..cell.tone end
    local signature=table.concat(parts,"|")
    if not force and signature==self.signature then return end
    self.signature=signature
    if screen.setBackgroundColor then screen.setBackgroundColor(textColors.black) end
    for y=1,height do
        screen.setCursorPos(1,y)
        if screen.setTextColor then screen.setTextColor(textColors[frame.tones[y] or "white"] or textColors.white) end
        screen.write(string.rep(" ",width))
        screen.setCursorPos(1,y)
        screen.write(frame.lines[y] or "")
        local right=frame.rights[y]
        if right then
            screen.setCursorPos(math.max(1,width-#right.text+1),y)
            if screen.setTextColor then screen.setTextColor(textColors[right.tone] or textColors.white) end
            screen.write(right.text)
        end
    end
    for _,cell in ipairs(frame.cells) do
        screen.setCursorPos(cell.x,cell.y)
        if screen.setTextColor then screen.setTextColor(textColors.white) end
        screen.write(cell.label)
        screen.setCursorPos(cell.x+cell.width-#cell.state,cell.y)
        if screen.setTextColor then screen.setTextColor(textColors[cell.tone] or textColors.white) end
        screen.write(cell.state)
    end
    if screen.setTextColor then screen.setTextColor(textColors.white) end
    screen.setCursorPos(1,height)
end

-- Section: Pixel renderer | Loading the separate web-only pixel file.

-- The pixel renderer (disk-builder/assets/install-pixels.lua) ships as its own
-- web-only file: web setup and core updates install it, floppy installs leave
-- it out. When it is present it adds Progress:canvas and Progress:flush.
Progress.PIXELS_PATH="/installer/progress_pixels.lua"
-- Helpers the pixel file shares with the text renderer.
local shared={clean=clean,stateTone=stateTone,stateLabel=stateLabel}

-- Summary: Add the pixel renderer from PIXELS_PATH (or path) once; true when it is available.
-- The file returns a function taking (Progress, shared). A missing, unreadable
-- or failing file leaves the text renderer as the only renderer.
function Progress.loadPixels(path)
    if Progress.canvas then return true end
    path=path or Progress.PIXELS_PATH
    if type(fs)~="table" or type(fs.exists)~="function" or type(loadfile)~="function" then return false end
    if not fs.exists(path) then return false end
    local ok,install=pcall(function() return assert(loadfile(path,nil,_ENV))() end)
    if not ok or type(install)~="function" then return false end
    local added=pcall(install,Progress,shared)
    return added and Progress.canvas~=nil
end

-- Summary: Return the screen to text mode after pixel drawing.
function Progress:close()
    if self.graphicsActive and self.screen.setGraphicsMode then
        pcall(self.screen.setGraphicsMode,0)
    end
    self.graphicsActive=false
end

-- Section: Drawing | Renderer choice, paced repaint and the panel cache.

-- Summary: Draw the current progress at most every 0.5 s unless forced.
-- Uses pixels while graphics is available; a failed or undersized pixel draw
-- returns the screen to text mode and switches this view to text for good.
-- Also refreshes os.__amaryllisInstallerProgress (status, rows and order as
-- plain values) every 0.5 s for the panel's Home page.
function Progress:draw(status,force)
    status=status or self.status or {}
    local now=self.now()
    -- Configuration can fail before the first yielding loop. Leave the initial
    -- frame budget available for its actionable error rather than a 0/0 flash.
    if not force and status.state=="starting" then return end
    if not force and now-self.lastDraw<0.5 then return end
    self.lastDraw=now
    if not self.repair and (not self.lastPanelCacheAt or now-self.lastPanelCacheAt>=0.5) then
        local cached={status={},rows={},order={}}
        for key,value in pairs(status) do
            if type(value)~="table" and type(value)~="function" then cached.status[key]=value end
        end
        for _,role in ipairs(self.order) do
            cached.order[#cached.order+1]=role
            cached.rows[role]={}
            for key,value in pairs(self.rows[role]) do
                if type(value)~="table" and type(value)~="function" then cached.rows[role][key]=value end
            end
        end
        os.__amaryllisInstallerProgress=cached
        self.lastPanelCacheAt=now
    end
    if self.graphics then
        local ok,drawn,issue=pcall(function()
            local canvas=self:canvas(status)
            return self:flush(canvas)
        end)
        if ok and drawn then return end
        self.graphicsIssue=ok and issue or drawn
        self.graphics=false
        self:close()
        self.signature=nil
    end
    self:drawText(status,force)
end

return Progress
