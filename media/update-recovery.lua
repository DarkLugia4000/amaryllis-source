-- Amaryllis core update transaction and recovery launcher.
-- Web setup (web-setup.lua) loads this file with the argument "library" and
-- calls Recovery.prepare: it stages the new core files and backups of the
-- installed ones on an update disk, installs this file on core, and points
-- core's /startup.lua at it. Every later boot runs this file with no argument
-- (Recovery.boot), which carries the transaction through its phases:
--   PREPARING       new files and backups are written to the update disk
--   READY           both sets are verified; core's programs are unchanged
--   APPLYING        core's files are replaced one at a time from the disk
--   VERIFYING BOOT  core starts once under supervision of this launcher
--   COMPLETE        core started and reached its package source
--   RESTORING       the backed-up files are copied back, one at a time
-- The transaction record on core and the transaction file on the disk carry
-- the same transaction ID; the record also names the disk ID, so another disk
-- (or the same disk reused) cannot supply files to this update.
local mode=...
local Recovery={}

-- Section: Constants | Paths, labels, phases and space margins.
local FOLDER="/installer/update"
local LAUNCHER=FOLDER.."/recovery.lua"
local RECORD=FOLDER.."/record.json"
local PREVIOUS_STARTUP=FOLDER.."/previous-startup.lua"
local NEXT_STARTUP=FOLDER.."/next-startup.lua"
-- The boot program written to /startup.lua while a transaction is open.
local STUB='assert(loadfile("/installer/update/recovery.lua",nil,_ENV))(...)\n'
local STARTUP_TEMP="/startup.lua.amaryllis-update"
-- Update disk layout: <mount>/amaryllis-update/transaction.json, /new/<path>, /old/<path>.
local DISK_ROOT="amaryllis-update"
local DISK_LABEL="amaryllis-update"
local TRANSACTION="transaction.json"
-- Labels the avionics recorders reserve (avionics/media.lua).
local RESERVED_LABELS={["amaryllis-debug"]=true,["amaryllis-waypoints"]=true,["amaryllis-destinations"]=true}
local PHASE_TEXT={PREPARING="PREPARING",READY="READY",APPLYING="APPLYING",VERIFYING_BOOT="VERIFYING BOOT",
    COMPLETE="COMPLETE",RESTORING="RESTORING"}
-- ComputerCraft charges every file at least 500 bytes; 512 rounds that up.
local MINIMUM_FILE_COST=512
-- Free bytes kept on core at every step of the replacement, for the runtime's
-- own records during the supervised boot (status, logs, vessel state).
local CORE_RESERVE=32768
-- Free bytes kept on the update disk after staging.
local DISK_RESERVE=4096
-- Seconds the supervised boot may take before it counts as failed.
local BOOT_SECONDS=180
-- The state reader's wired update request (avionics/state_update.lua).
local STATE_PROTOCOL,CORE_CHANNEL,STATE_CHANNEL="amaryllis.state.v1",45130,45131
local WHITE,GRAY,CYAN,YELLOW,RED,GREEN=colors.white,colors.gray,colors.cyan,colors.yellow,colors.red,colors.lime
local LIGHT=colors.lightGray

-- Section: Files | Byte-exact reads, verified writes and checksums.

-- Summary: Compute the Adler-32 checksum of data as 8 uppercase hex digits.
-- Yields once per 64 KiB so a 1.7 MB program does not hold the computer.
-- The Unicode BIOS exposes the original byte-oriented operations here.
local byteLength = type(unicode) == "table" and unicode.byte_len or string.len
local byteSlice = type(unicode) == "table" and unicode.byte_sub or string.sub
local function adler(data)
    local a,b=1,0
    for i=1,byteLength(data) do
        a=(a+data:byte(i))%65521
        b=(b+a)%65521
        if i%65536==0 then
            os.queueEvent("amaryllis_yield")
            os.pullEvent("amaryllis_yield")
        end
    end
    return string.format("%04X%04X",b,a)
end

-- Summary: Return the file's bytes, or nil when the file is absent.
local function readFile(path)
    local h=fs.open(path,"rb")
    if not h then return nil end
    local data=h.readAll() or ""
    h.close()
    return data
end

-- Summary: Describe data by its size and checksum, as the record stores it.
local function describe(data)
    return {bytes=byteLength(data),adler32=adler(data)}
end

-- Summary: True when data has exactly the recorded size and checksum.
local function matches(data,expected)
    return data~=nil and type(expected)=="table" and byteLength(data)==expected.bytes and adler(data)==expected.adler32
end

-- Bytes per write call; progress screens advance once per piece.
local WRITE_PIECE=65536

-- Summary: Write data to path in WRITE_PIECE pieces and read it back; errors name the path.
-- An existing file is deleted first, so its space is free before the write.
-- onBytes(written), when given, runs after each piece with the bytes written so far.
-- A write that runs out of space or reads back different bytes raises
-- "WRITE FAILED" or "WRITE CHECK FAILED"; the partial file is left for the
-- next attempt to replace.
local function writeVerified(path,data,onBytes)
    local dir=fs.getDir(path)
    if dir~="" and not fs.exists(dir) then fs.makeDir(dir) end
    if fs.exists(path) then fs.delete(path) end
    local ok,issue=pcall(function()
        local h=assert(fs.open(path,"wb"),"cannot open")
        local wrote,why=pcall(function()
            local length=byteLength(data)
            for first=1,math.max(length,1),WRITE_PIECE do
                local last=math.min(length,first+WRITE_PIECE-1)
                h.write(byteSlice(data,first,last))
                if onBytes then onBytes(last) end
            end
        end)
        h.close()
        if not wrote then error(why,0) end
    end)
    if not ok then error("WRITE FAILED: "..path.." ("..tostring(issue)..")",0) end
    if readFile(path)~=data then error("WRITE CHECK FAILED: "..path,0) end
end

-- Summary: Encode a record as JSON.
local function encode(value)
    return textutils.serializeJSON(value)
end

-- Summary: Decode a JSON file into a table, or nil when absent or invalid.
local function readJSON(path)
    local data=readFile(path)
    local value=data and textutils.unserializeJSON(data)
    return type(value)=="table" and value or nil
end

-- Summary: ComputerCraft space charged for one file of n bytes.
local function cost(n)
    return math.max(n,MINIMUM_FILE_COST)
end

-- Section: Transaction record | The update record on core's internal storage.

-- Summary: Save the record through RECORD..".new" and a rename on core.
-- The new copy is written and read back first; the committed record is then
-- replaced by a rename on the same drive, so a restart at any point leaves
-- either the previous or the new record readable.
local function saveRecord(record)
    writeVerified(RECORD..".new",encode(record))
    if fs.exists(RECORD) then fs.delete(RECORD) end
    fs.move(RECORD..".new",RECORD)
end

-- Summary: Load the record, preferring a complete RECORD..".new" left by an interrupted save.
-- Returns nil when core has no update record.
local function readRecord()
    local pending=readJSON(RECORD..".new")
    if pending and pending.schemaVersion==1 then
        if fs.exists(RECORD) then fs.delete(RECORD) end
        fs.move(RECORD..".new",RECORD)
    elseif fs.exists(RECORD..".new") then
        fs.delete(RECORD..".new")
    end
    local record=readJSON(RECORD)
    if record and record.schemaVersion==1 and type(record.transaction)=="string" then return record end
    return nil
end

-- Summary: True while /startup.lua is this launcher's boot program.
function Recovery.stubInstalled()
    return readFile("/startup.lua")==STUB
end

-- Summary: Replace /startup.lua with data through a verified temporary file and a rename.
local function writeStartup(data)
    writeVerified(STARTUP_TEMP,data)
    if fs.exists("/startup.lua") then fs.delete("/startup.lua") end
    fs.move(STARTUP_TEMP,"/startup.lua")
    if readFile("/startup.lua")~=data then error("WRITE CHECK FAILED: /startup.lua",0) end
end

-- Section: Update disk | Classify, select and locate the update disk.

-- Summary: List attached disk drives that hold a mounted disk.
-- Each entry carries the drive name, mount path, disk ID and label (nil when unlabelled).
local function drives()
    local found={}
    if not peripheral or not disk then return found end
    for _,name in ipairs(peripheral.getNames()) do
        local mounted,path=pcall(disk.getMountPath,name)
        if mounted and type(path)=="string" then
            local _,id=pcall(disk.getID,name)
            local _,label=pcall(disk.getLabel,name)
            found[#found+1]={name=name,mount=path,id=type(id)=="number" and id or nil,
                label=type(label)=="string" and label~="" and label or nil}
        end
    end
    return found
end

-- Summary: Classify one mounted disk for the update.
-- "update": labelled amaryllis-update, or holding an amaryllis-update folder.
-- "blank": unlabelled and empty; it may be labelled and used.
-- "conflict": update content together with debug or waypoint content or labels.
-- "other": every other disk, including installer disks.
function Recovery.diskKind(drive)
    local root=fs.combine(drive.mount,DISK_ROOT)
    local destinations=fs.combine(drive.mount,"amaryllis-destinations.json")
    local recorder=fs.exists(fs.combine(drive.mount,"amaryllis-logs"))
    local waypoints=fs.exists(destinations) or fs.exists(destinations..".bak")
    local label=drive.label and drive.label:lower() or nil
    if label==DISK_LABEL or fs.exists(root) then
        if recorder or waypoints or (label and RESERVED_LABELS[label]) then return "conflict" end
        return "update"
    end
    if not label and #fs.list(drive.mount)==0 then return "blank" end
    return "other"
end

-- Summary: Choose the one update disk, or the one blank disk.
-- Returns the drive entry and true when it is a blank disk to label.
-- Errors name what to insert or remove; nothing is written here.
function Recovery.selectDisk()
    local assigned,blank,conflicts={},{},0
    for _,drive in ipairs(drives()) do
        local kind=Recovery.diskKind(drive)
        if kind=="update" and drive.id then assigned[#assigned+1]=drive
        elseif kind=="blank" and drive.id then blank[#blank+1]=drive
        elseif kind=="conflict" then conflicts=conflicts+1 end
    end
    if #assigned==1 then return assigned[1],false end
    if #assigned>1 then error("SEVERAL UPDATE DISKS: LEAVE ONE INSERTED",0) end
    if #blank==1 then return blank[1],true end
    if #blank>1 then error("SEVERAL BLANK DISKS: LABEL ONE "..DISK_LABEL,0) end
    if conflicts>0 then error("UPDATE DISK ALSO HOLDS DEBUG OR WAYPOINT DATA: USE A SEPARATE DISK",0) end
    error("INSERT A BLANK DISK OR ONE LABELLED "..DISK_LABEL,0)
end

-- Summary: Find the record's update disk by disk ID and transaction ID.
-- Returns the drive entry with root set to its amaryllis-update folder.
-- A missing disk, a different disk or the same disk with another transaction
-- raises an error naming the expected disk ID.
local function findDisk(record)
    local wanted=record.disk and record.disk.id
    for _,drive in ipairs(drives()) do
        if drive.id==wanted then
            local root=fs.combine(drive.mount,DISK_ROOT)
            local transaction=readJSON(fs.combine(root,TRANSACTION))
            if transaction and transaction.transaction==record.transaction and transaction.coreID==record.coreID then
                drive.root=root
                return drive
            end
            error("UPDATE DISK #"..tostring(wanted).." HOLDS ANOTHER TRANSACTION",0)
        end
    end
    error("INSERT UPDATE DISK #"..tostring(wanted),0)
end

-- Summary: Disk path of a staged file: root/new<path> for the new release, root/old<path> for backups.
local function staged(root,set,path)
    return fs.combine(fs.combine(root,set),path)
end

-- Section: Space | Peak space on core and on the update disk.

-- Summary: Count the folders that a set of paths creates under root (each costs one file).
local function folders(paths)
    local seen,count={},0
    for _,path in ipairs(paths) do
        local dir=fs.getDir(path)
        while dir~="" and dir~="/" and not seen[dir] do
            seen[dir]=true
            count=count+1
            dir=fs.getDir(dir)
        end
    end
    return count
end

-- Summary: Peak bytes the transaction needs on core and on the disk.
-- plan.files lists {path, data (new bytes or nil), old (installed bytes or nil)}
-- in replacement order; plan.startup and plan.previousStartup are the new and
-- installed /startup.lua; plan.launcher is this file; plan.recordBytes the
-- record's size.
-- Core: the launcher, both startups and two copies of the record are written
-- first; then each step frees the installed file and writes its replacement.
-- The lowest free value over those steps must stay at or above CORE_RESERVE.
-- Disk: every new file, every backup, both startups, the transaction file and
-- one file charge per folder, plus DISK_RESERVE.
-- Returns coreShortfall (bytes, 0 when it fits), diskNeed, coreLowest and
-- coreNeed (the free bytes core must start with).
function Recovery.space(plan,coreFree)
    local start=coreFree=="unlimited" and math.huge or coreFree
    local free=start
    free=free-cost(byteLength(plan.launcher))-cost(byteLength(plan.startup))-cost(byteLength(plan.previousStartup))
    free=free-2*cost(plan.recordBytes)-MINIMUM_FILE_COST
    local lowest=free
    for _,item in ipairs(plan.files) do
        if item.old then free=free+cost(byteLength(item.old)) end
        if item.data then
            free=free-cost(byteLength(item.data))
            -- A file new to core may also create its folder.
            if not item.old then free=free-MINIMUM_FILE_COST end
        end
        lowest=math.min(lowest,free)
    end
    local diskNeed=DISK_RESERVE+cost(plan.transactionBytes)+cost(byteLength(plan.startup))+cost(byteLength(plan.previousStartup))
    local paths={"/new/startup.lua","/old/startup.lua"}
    for _,item in ipairs(plan.files) do
        if item.data then
            diskNeed=diskNeed+cost(byteLength(item.data))
            paths[#paths+1]="/new"..item.path
        end
        if item.old then
            diskNeed=diskNeed+cost(byteLength(item.old))
            paths[#paths+1]="/old"..item.path
        end
    end
    diskNeed=diskNeed+MINIMUM_FILE_COST*(folders(paths)+1)
    local coreNeed=start==math.huge and 0 or start-lowest+CORE_RESERVE
    return math.max(0,CORE_RESERVE-lowest),diskNeed,lowest,coreNeed
end

-- Section: Screen | Terminal output for the launcher and web setup.

-- Summary: Write one terminal row, cleared and cut to the screen width.
local function line(y,text,color)
    local w=term.getSize()
    term.setCursorPos(1,y)
    term.clearLine()
    term.setTextColor(color or WHITE)
    term.write(tostring(text):sub(1,w))
end

-- Summary: Split text into rows of at most width characters, breaking at spaces where possible.
local function wrap(text,width)
    local rows={}
    while #text>width do
        local cut=text:sub(1,width+1):match("^.*() ")
        if not cut or cut<=1 then cut=width+1 end
        rows[#rows+1]=text:sub(1,cut-1)
        text=text:sub(cut):gsub("^ +","")
    end
    rows[#rows+1]=text
    return rows
end

-- Summary: Clear the terminal and write the title row.
local function screen(title)
    term.setBackgroundColor(colors.black)
    term.clear()
    line(1,title,CYAN)
end

-- Summary: Ask a y/n question on the bottom row; true for y.
local function confirm(prompt)
    local _,h=term.getSize()
    line(h,prompt.." (y/n)",YELLOW)
    while true do
        local _,ch=os.pullEvent("char")
        ch=ch:lower()
        if ch=="y" then return true elseif ch=="n" then return false end
    end
end

-- Summary: Show a titled message and count down restartSeconds, or wait for a key when nil.
-- Any key ends the countdown early; the caller restarts the computer afterwards.
local function message(title,lines,color,restartSeconds)
    screen(title)
    for i,text in ipairs(lines) do line(2+i,text,color) end
    local _,h=term.getSize()
    if not restartSeconds then
        line(h,"Press any key",GRAY)
        os.pullEvent("key")
        return
    end
    Recovery.countdown(restartSeconds)
end

-- Summary: Format a byte count as megabytes (10^6 bytes) with two decimals.
local function mb(bytes)
    return string.format("%.2f MB",(bytes or 0)/1e6)
end
Recovery.mb=mb

-- Summary: Write left at column 2 and right ending at the last column, on one cleared row.
local function columns(y,left,right,leftColor,rightColor)
    local w=term.getSize()
    line(y," "..left,leftColor)
    if right and right~="" then
        term.setCursorPos(math.max(#left+3,w-#right),y)
        term.setTextColor(rightColor or GRAY)
        term.write(right)
    end
end

-- Summary: Draw a progress bar on row y: lime cells for the done fraction (0-1), gray for the rest, then the percentage.
local function bar(y,fraction)
    local w=term.getSize()
    local width=w-15
    fraction=math.max(0,math.min(1,fraction or 0))
    local filled=math.floor(fraction*width+.5)
    term.setCursorPos(1,y)
    term.clearLine()
    term.setCursorPos(2,y)
    term.setBackgroundColor(colors.lime)
    term.write(string.rep(" ",filled))
    term.setBackgroundColor(colors.gray)
    term.write(string.rep(" ",width-filled))
    term.setBackgroundColor(colors.black)
    term.setTextColor(WHITE)
    term.write(string.format("  %3d%%",math.floor(fraction*100+.5)))
end

-- Summary: Write one checklist or phase row: a mark (+ done, > active, x stopped, blank pending), text and an optional note.
-- The note starts at column noteColumn (default 21), or 2 columns after a longer text.
local function mark(y,state,text,note,noteColumn)
    local symbol={done="+",active=">",stopped="x"}
    local color=({done=LIGHT,active=YELLOW,stopped=RED})[state] or GRAY
    term.setCursorPos(1,y)
    term.clearLine()
    term.setTextColor(({done=GREEN,active=YELLOW,stopped=RED})[state] or GRAY)
    term.write(" "..(symbol[state] or " ").." ")
    term.setTextColor(color)
    term.write(text)
    if note and note~="" then
        term.setCursorPos(math.max(noteColumn or 21,#text+6),y)
        term.setTextColor(WHITE)
        term.write(note)
    end
end

-- Summary: Write the title row and row 2: the installed release label, an arrow and the new release label.
local function header(title,color,fromLabel,toLabel)
    term.setBackgroundColor(colors.black)
    term.clear()
    line(1,title,color or CYAN)
    term.setCursorPos(2,2)
    if fromLabel then
        term.setTextColor(GRAY)
        term.write(fromLabel.." -> ")
    end
    term.setTextColor(WHITE)
    term.write(toLabel or "")
end

-- Summary: Labels for row 2 of a transaction's screens, from the record (release IDs when labels are absent).
local function labels(record)
    return record.fromLabel or tostring(record.from),record.toLabel or tostring(record.releaseId)
end

local PHASES={"PREPARING","READY","APPLYING","VERIFYING_BOOT","COMPLETE"}

-- Summary: Draw the phase list on rows 4-8 for the record's phase.
-- state "active" marks the current phase >, "stopped" marks it x, "done"
-- marks every phase +. During RESTORING the list ends at the phase the
-- restore started from (x) followed by RESTORING. note follows the current
-- phase's name.
local function phaseList(record,state,note)
    local rows={}
    if record.phase=="RESTORING" then
        for _,phase in ipairs(PHASES) do
            if phase==(record.restoreFrom or "APPLYING") then
                rows[#rows+1]={"stopped",phase,record.restoreNote}
                break
            end
            rows[#rows+1]={"done",phase}
        end
        rows[#rows+1]={state=="stopped" and "stopped" or "active","RESTORING",note}
    else
        local reached=false
        for _,phase in ipairs(PHASES) do
            if state=="done" then
                rows[#rows+1]={"done",phase}
            elseif phase==record.phase then
                rows[#rows+1]={state,phase,note}
                reached=true
            else
                rows[#rows+1]={reached and "pending" or "done",phase}
            end
        end
    end
    for i,row in ipairs(rows) do mark(3+i,row[1],PHASE_TEXT[row[2]],row[3]) end
end

-- Summary: Count down restartSeconds on the bottom row; any key ends it early.
function Recovery.countdown(restartSeconds)
    local _,h=term.getSize()
    local remaining=restartSeconds
    while remaining>0 do
        line(h,"Restarting in "..remaining.." s (any key: now)",GRAY)
        local timer=os.startTimer(1)
        while true do
            local event,value=os.pullEvent()
            if event=="key" then
                pcall(os.cancelTimer,timer)
                return
            end
            if event=="timer" and value==timer then break end
        end
        remaining=remaining-1
    end
end

-- Section: Preparation screen | Steps, current file and space during Recovery.prepare.
local Preparation={}
Preparation.__index=Preparation

-- Summary: Create the preparation screen for core coreID updating from fromLabel to toLabel.
-- It lists five steps: the two downloads (run by web setup), staging,
-- backups and the launcher (run by Recovery.prepare). Each method redraws
-- the whole screen.
function Recovery.preparation(coreID,fromLabel,toLabel)
    return setmetatable({coreID=coreID,from=fromLabel,to=toLabel,steps={
        {text="Download release files"},{text="Download core programs"},{text="Stage new files"},
        {text="Back up core's files"},{text="Install recovery launcher"}}},Preparation)
end

-- Summary: Make step index active (earlier steps done) and set its note; redraws.
function Preparation:step(index,note)
    for i,step in ipairs(self.steps) do
        if i<index then step.state="done" elseif i==index then step.state="active" end
    end
    if note then self.steps[index].note=note end
    self.item=nil
    self:draw()
end

-- Summary: Set the active step's note and the current item row: its text, size and bar fraction (0-1); redraws.
function Preparation:progress(note,text,bytes,fraction)
    for _,step in ipairs(self.steps) do
        if step.state=="active" then step.note=note end
    end
    self.item={text=text,bytes=bytes,fraction=fraction}
    self:draw()
end

-- Summary: Show the space rows: disk {id,need,free} and core {need,free} in bytes; redraws.
function Preparation:space(diskSpace,coreSpace)
    self.disk=diskSpace
    self.core=coreSpace
    self:draw()
end

-- Summary: Mark every step done and title the screen CORE UPDATE READY; redraws.
function Preparation:ready()
    for _,step in ipairs(self.steps) do step.state="done" end
    self.item=nil
    self.done=true
    self:draw()
end

-- Summary: Draw the preparation screen from its state.
-- Rows: 1 title, 2 release labels, 4-8 steps, 10-11 current item and bar,
-- 13-14 space on the disk and on core (free in lime when it covers the need,
-- red when short), 18 the disk to leave inserted, 19 the key prompt once ready.
function Preparation:draw()
    local title=(self.done and "CORE UPDATE READY" or "AMARYLLIS CORE UPDATE").." | CORE #"..self.coreID
    header(title,self.done and YELLOW or CYAN,self.from,self.to)
    for i,step in ipairs(self.steps) do
        local text=step.text
        if i==3 and self.disk then text=text..", disk #"..self.disk.id end
        mark(3+i,step.state or "pending",text,step.note,32)
    end
    if self.item then
        columns(10,self.item.text,self.item.bytes and mb(self.item.bytes) or "",WHITE,GRAY)
        bar(11,self.item.fraction)
    end
    local function spaceRow(y,name,space)
        if not space then return end
        local enough=space.free=="unlimited" or space.free>=space.need
        line(y," "..name..string.rep(" ",9-#name).."needs "..mb(space.need),WHITE)
        term.setCursorPos(30,y)
        term.setTextColor(enough and GREEN or RED)
        term.write("free "..(space.free=="unlimited" and "unlimited" or mb(space.free)))
    end
    spaceRow(13,self.disk and ("Disk #"..self.disk.id) or "Disk",self.disk)
    spaceRow(14,"Core",self.core)
    local _,h=term.getSize()
    if self.disk then line(h-1," Leave disk #"..self.disk.id.." inserted.",GRAY) end
    if self.done then line(h,"Any key: restart and replace core's programs",YELLOW) end
end

-- Summary: Wait for seconds through a timer event.
local function wait(seconds)
    local timer=os.startTimer(seconds)
    repeat
        local _,value=os.pullEvent("timer")
    until value==timer
end

-- Section: Preparation | Stage new files and backups, then hand core to the launcher.

-- Summary: Delete the update folder on the record's disk when that disk is present.
-- Missing disks are skipped; completion and cancellation do not need the disk.
local function clearDisk(record)
    local ok,drive=pcall(findDisk,record)
    if ok then fs.delete(drive.root) end
end

-- Summary: Remove core's update folder and the matching disk folder after a failed preparation.
local function abandon(record)
    if record then clearDisk(record) end
    if fs.exists(FOLDER) then fs.delete(FOLDER) end
end

-- Summary: Prepare the transaction and install the launcher (PREPARING -> READY).
-- spec.id: core's computer ID; spec.base, spec.releaseId, spec.from: the new
-- release address, its ID and the installed release ID; spec.files: ordered
-- {path, data} for every file the new release writes (data nil to remove);
-- spec.replace: folders whose other files are removed (backed up first);
-- spec.startup: the new /startup.lua; spec.launcher: this file's bytes;
-- spec.fromLabel, spec.toLabel: release labels for the screens;
-- spec.view: the preparation screen (Recovery.preparation), steps 3-5.
-- spec.admit: optional live authorization callback checked after staging and
-- again immediately before installing the recovery startup.
-- Steps: select the disk, check space on both drives, write the transaction
-- file, stage and verify every new file, back up and verify every file it
-- replaces or removes, install the launcher, record READY and point
-- /startup.lua at the launcher. Core's programs stay unchanged throughout;
-- any failure removes the staged files and the record and raises the error.
-- Returns the READY record.
function Recovery.prepare(spec)
    local view=spec.view or Recovery.preparation(spec.id,spec.fromLabel,spec.toLabel)
    if readRecord() and Recovery.stubInstalled() then error("A CORE UPDATE IS ALREADY OPEN; RESTART CORE",0) end
    if fs.exists(FOLDER) then fs.delete(FOLDER) end
    view:step(3,"selecting disk")
    local drive,blank=Recovery.selectDisk()
    local root=fs.combine(drive.mount,DISK_ROOT)
    -- An earlier transaction from this core that never reached READY is replaced.
    local earlier=readJSON(fs.combine(root,TRANSACTION))
    if earlier and earlier.coreID~=spec.id then
        error("UPDATE DISK #"..drive.id.." HOLDS AN UPDATE FOR CORE #"..tostring(earlier.coreID),0)
    end
    if fs.exists(root) then fs.delete(root) end
    -- Collect the installed files the transaction replaces or removes.
    local listed,items={},{}
    for _,file in ipairs(spec.files) do
        listed[file.path]=true
        items[#items+1]={path=file.path,data=file.data,old=readFile(file.path)}
    end
    for _,folder in ipairs(spec.replace or {}) do
        if fs.exists(folder) then
            for _,name in ipairs(fs.list(folder)) do
                local path=fs.combine(folder,name)
                if path:sub(1,1)~="/" then path="/"..path end
                if not listed[path] and not fs.isDir(path) then
                    items[#items+1]={path=path,old=readFile(path)}
                end
            end
        end
    end
    -- The installation record is replaced last, after every program file.
    table.sort(items,function(a,b)
        local la,lb=a.path=="/amaryllis-install.json",b.path=="/amaryllis-install.json"
        if la~=lb then return lb end
        return a.path<b.path
    end)
    local previousStartup=readFile("/startup.lua") or ""
    -- Transaction ID: core ID, start time in UTC milliseconds and a random part.
    -- "%.0f" carries the 13-digit time; "%d" is limited to 32 bits on some Lua builds.
    local started=os.epoch and os.epoch("utc") or os.clock()*1000
    local record={schemaVersion=1,transaction=string.format("%d-%.0f-%06d",spec.id,math.floor(started),
        math.random(0,999999)),
        coreID=spec.id,disk={id=drive.id},phase="PREPARING",base=spec.base,releaseId=spec.releaseId,
        from=spec.from,fromLabel=spec.fromLabel,toLabel=spec.toLabel,applied=0,restored=0,files={}}
    for _,item in ipairs(items) do
        record.files[#record.files+1]={path=item.path,new=item.data and describe(item.data) or nil,
            old=item.old and describe(item.old) or nil}
    end
    record.startup={new=describe(spec.startup),old=describe(previousStartup)}
    local transaction=encode({schemaVersion=1,transaction=record.transaction,coreID=spec.id,
        releaseId=spec.releaseId,from=spec.from})
    local coreFree=fs.getFreeSpace("/")
    local shortfall,diskNeed,_,coreNeed=Recovery.space({files=items,startup=spec.startup,previousStartup=previousStartup,
        launcher=spec.launcher,recordBytes=byteLength(encode(record))+256,transactionBytes=byteLength(transaction)},coreFree)
    local diskFree=fs.getFreeSpace(drive.mount)
    view:space({id=drive.id,need=diskNeed,free=diskFree},{need=coreNeed,free=coreFree})
    if diskFree~="unlimited" and diskFree<diskNeed then
        error("UPDATE DISK #"..drive.id.." NEEDS "..diskNeed.." BYTES; "..diskFree.." FREE",0)
    end
    if shortfall>0 then error("CORE NEEDS "..shortfall.." MORE FREE BYTES FOR THE UPDATE",0) end
    local ok,issue=pcall(function()
        if blank then pcall(disk.setLabel,drive.name,DISK_LABEL) end
        writeVerified(fs.combine(root,TRANSACTION),transaction)
        saveRecord(record)
        -- Summary: Copy one set (new files or backups) to the disk with per-piece progress on step index.
        -- The step's note counts files and bytes written to the disk so far.
        local function copySet(index,set,field,startup)
            local list={}
            for _,item in ipairs(items) do
                if item[field] then list[#list+1]={path=item.path,data=item[field]} end
            end
            list[#list+1]={path="/startup.lua",data=startup}
            view:step(index,"0/"..#list)
            local written=0
            for i,item in ipairs(list) do
                local data=item.data
                writeVerified(staged(root,set,item.path),data,function(bytes)
                    view:progress(i.."/"..#list.."  "..mb(written+bytes),item.path,byteLength(data),byteLength(data)>0 and bytes/byteLength(data) or 1)
                end)
                written=written+byteLength(data)
            end
        end
        -- New files: written to the disk and read back against the release data.
        copySet(3,"new","data",spec.startup)
        -- Backups: every installed file the transaction replaces or removes.
        copySet(4,"old","old",previousStartup)
        if spec.admit and not spec.admit() then error("PAUSE or STOP SYSTEMS before updating core",0) end
        -- The launcher and both startups stay on core for every later boot.
        view:step(5)
        writeVerified(LAUNCHER,spec.launcher)
        writeVerified(PREVIOUS_STARTUP,previousStartup)
        writeVerified(NEXT_STARTUP,spec.startup)
        record.phase="READY"
        saveRecord(record)
        if spec.admit and not spec.admit() then error("PAUSE or STOP SYSTEMS before updating core",0) end
        writeStartup(STUB)
    end)
    if not ok then
        abandon(record)
        error(issue,0)
    end
    view:ready()
    return record,drive
end

-- Section: Replacement | APPLYING and RESTORING, one verified file at a time.

-- Summary: Draw a replacement or restore screen.
-- view: {verb, path, bytes (file size), written (bytes of this file so far),
-- done (bytes of all files so far), total (bytes of all files), note
-- (phase-list note), diskID}. Rows: 1 title, 2 release labels, 4-8 phases,
-- 10-11 current file and its bar, 13-14 all files and their bar, 16 the
-- disk and core's free space, 18 the disk to leave inserted.
local function transferScreen(record,view)
    local from,to=labels(record)
    header("AMARYLLIS CORE UPDATE | CORE #"..record.coreID,CYAN,from,to)
    phaseList(record,"active",view.note)
    if view.path then
        columns(10,view.verb.." "..view.path,mb(view.bytes),WHITE,GRAY)
        bar(11,view.bytes>0 and view.written/view.bytes or 1)
    end
    columns(13,"All files",mb(view.done).." of "..mb(view.total),WHITE,GRAY)
    bar(14,view.total>0 and view.done/view.total or 1)
    line(16," Disk #"..record.disk.id.." ",WHITE)
    term.setTextColor(GREEN)
    term.write("inserted")
    local free=fs.getFreeSpace("/")
    term.setCursorPos(30,16)
    term.setTextColor(LIGHT)
    term.write("Core free "..(free=="unlimited" and "unlimited" or mb(free)))
    line(18," Leave disk #"..record.disk.id.." inserted.",GRAY)
end

-- Summary: Copy one file set from the disk to core with a progress screen.
-- set: "new" (APPLYING, record.applied, entry.new) or "old" (RESTORING,
-- record.restored, entry.old). Each step reads the disk copy and checks its
-- size and Adler-32 against the record (else raises damagedText..path),
-- frees the installed file, writes the disk copy in pieces and reads it
-- back, then records the step. A file already holding the expected bytes is
-- kept; an entry without that version is deleted from core.
local function transfer(record,drive,set,counter,damagedText,verb)
    local field=set=="new" and "new" or "old"
    local total,done=0,0
    for i,entry in ipairs(record.files) do
        if entry[field] then
            total=total+entry[field].bytes
            if i<=record[counter] then done=done+entry[field].bytes end
        end
    end
    local view={verb=verb,total=total,done=done}
    for i=record[counter]+1,#record.files do
        local entry=record.files[i]
        local expected=entry[field]
        view.note=(i-1).."/"..#record.files.." files"
        view.path,view.bytes,view.written=entry.path,expected and expected.bytes or 0,0
        transferScreen(record,view)
        if expected then
            local data=readFile(staged(drive.root,set,entry.path))
            if not matches(data,expected) then error(damagedText..entry.path,0) end
            if readFile(entry.path)~=data then
                writeVerified(entry.path,data,function(bytes)
                    view.written=bytes
                    transferScreen(record,{verb=verb,path=entry.path,bytes=byteLength(data),written=bytes,
                        done=view.done+bytes,total=total,note=view.note})
                end)
            end
            view.done=view.done+expected.bytes
        elseif fs.exists(entry.path) then
            fs.delete(entry.path)
        end
        record[counter]=i
        saveRecord(record)
    end
    view.note=#record.files.."/"..#record.files.." files"
    view.path=nil
    transferScreen(record,view)
end

-- Summary: Check that core's files still match their backups before the first replacement.
-- Raises "CORE FILE CHANGED AFTER BACKUP" naming the first file that differs.
local function checkInstalled(record)
    local total,done=0,0
    for _,entry in ipairs(record.files) do total=total+(entry.old and entry.old.bytes or 0) end
    for i,entry in ipairs(record.files) do
        local bytes=entry.old and entry.old.bytes or 0
        transferScreen(record,{verb="Checking",path=entry.path,bytes=bytes,written=0,done=done,total=total,
            note="checking "..i.."/"..#record.files})
        local current=readFile(entry.path)
        local same=entry.old and matches(current,entry.old) or (not entry.old and current==nil)
        if not same then error("CORE FILE CHANGED AFTER BACKUP: "..entry.path,0) end
        done=done+bytes
    end
end

-- Summary: Replace core's files from the disk (READY/APPLYING -> VERIFYING_BOOT).
-- Checks core's files against their backups once (READY), then copies the
-- "new" set (transfer); progress is kept in record.applied, so a restart
-- resumes at the first unrecorded file. Damaged staged files stop the
-- replacement with "STAGED FILE DAMAGED".
function Recovery.apply(record)
    local drive=findDisk(record)
    if record.phase=="READY" then
        checkInstalled(record)
        record.phase="APPLYING"
        saveRecord(record)
    end
    transfer(record,drive,"new","applied","STAGED FILE DAMAGED: ","Replacing")
    local nextStartup=readFile(NEXT_STARTUP)
    if not matches(nextStartup,record.startup.new) then error("STAGED FILE DAMAGED: "..NEXT_STARTUP,0) end
    record.phase="VERIFYING_BOOT"
    record.bootAttempts=0
    saveRecord(record)
end

-- Summary: Copy every backed-up file back to core and remove files the update added.
-- Records the phase the restore started from (shown as stopped), then copies
-- the "old" set (transfer); progress is kept in record.restored, so a restart
-- continues the restore. Damaged backups stop with "BACKUP DAMAGED".
-- Afterwards core's previous startup is put back and the transaction is closed.
function Recovery.restore(record)
    local drive=findDisk(record)
    if record.phase~="RESTORING" then
        record.restoreFrom=record.phase
        record.restoreNote=record.phase=="APPLYING" and ("stopped at "..record.applied.."/"..#record.files)
            or ("attempt "..tostring(record.bootAttempts))
        record.phase="RESTORING"
        record.restored=0
        saveRecord(record)
    end
    transfer(record,drive,"old","restored","BACKUP DAMAGED: ","Restoring")
    local previous=readFile(PREVIOUS_STARTUP)
    if not matches(previous,record.startup.old) then error("BACKUP DAMAGED: /startup.lua",0) end
    writeStartup(previous)
    clearDisk(record)
    fs.delete(FOLDER)
end

-- Summary: Close a transaction before any program changed (PREPARING/READY).
-- Puts core's previous startup back and removes the staged files when the disk is present.
function Recovery.cancel(record)
    local previous=readFile(PREVIOUS_STARTUP)
    if previous and matches(previous,record.startup and record.startup.old) then writeStartup(previous) end
    clearDisk(record)
    fs.delete(FOLDER)
end

-- Section: Boot check | Supervised first start of the new programs.

-- Summary: Fetch one URL as raw bytes, three attempts, HTTP 200 only; nil and a reason on failure.
local function fetch(url)
    local last
    for attempt=1,3 do
        local response,why,failed=http.get({url=url,binary=true})
        if response then
            local code=response.getResponseCode()
            local data=response.readAll() or ""
            response.close()
            if code==200 then return data end
            last="HTTP "..tostring(code)
        else
            last=tostring(why)
            if failed then pcall(failed.close) end
        end
        if attempt<3 then wait(attempt) end
    end
    return nil,last
end

-- Summary: Verify the new release's web source before completing a core update.
-- Verify every distinct object before discarding a matching local store.
-- With no matching store, the smallest object is the boot-time connectivity check.
function Recovery.checkPackages()
    local raw=readFile("/installer/library.json")
    local catalog=raw and textutils.unserializeJSON(raw)
    assert(type(catalog)=="table" and type(catalog.files)=="table" and #catalog.files>0,"Package catalog unavailable")
    assert(http,"HTTP is disabled; core's packages come from its web release")
    local web=readJSON("/installer/web/source.json")
    assert(web and type(web.base)=="string","Core has no web release address")
    local head,tail=web.base:match("^(https://raw%.githubusercontent%.com/[^/]+/[^/]+/)%x+(/media/)$")
    local function verify(entry)
        local data,why=fetch(web.base.."objects/"..entry.object)
        if not data and head then data=fetch(head.."release"..tail.."objects/"..entry.object) end
        assert(data,"Package download failed ("..tostring(why)..")")
        assert(byteLength(data)==entry.bytes and adler(data)==entry.adler32,"Package "..entry.path.." failed its check")
    end
    local matchingStore=readFile("/installer/local-library/catalog.json")==raw
    if matchingStore then
        local seen={}
        for _,entry in ipairs(catalog.files) do
            if not seen[entry.object] then
                verify(entry)
                seen[entry.object]=true
            end
        end
    else
        local smallest=catalog.files[1]
        for _,entry in ipairs(catalog.files) do
            if entry.bytes<smallest.bytes then smallest=entry end
        end
        verify(smallest)
    end
    return "web release",matchingStore
end

-- Summary: True once core's runtime reports itself running as this core with a valid identity.
local function coreStarted(id)
    local runtime=os.__amaryllisRuntime
    return type(runtime)=="table" and runtime.running~=false and runtime.coreID==id and runtime.identityValid==true
end

-- Summary: Draw the VERIFYING BOOT screen: phases, the three checks and the time waited (seconds of BOOT_SECONDS).
local function bootScreen(record,checks,elapsed)
    local from,to=labels(record)
    header("AMARYLLIS CORE UPDATE | CORE #"..record.coreID,CYAN,from,to)
    phaseList(record,"active","attempt "..tostring(record.bootAttempts))
    for i,check in ipairs(checks) do
        mark(9+i,check.state or "pending",check.text)
    end
    columns(14,"Waiting",elapsed.." of "..BOOT_SECONDS.." s",WHITE,GRAY)
    bar(15,elapsed/BOOT_SECONDS)
end

-- Summary: Start the new programs once and confirm them (VERIFYING_BOOT -> COMPLETE).
-- Runs the new startup as a coroutine drawing into a hidden window, so this
-- screen stays visible, and resumes it with every event it waits for. The
-- checks: the programs start (their first run returns or waits without an
-- error), core's runtime reports a valid identity as this core, and one
-- package is read from the package source (Recovery.checkPackages). A
-- 1-second timer counts the wait up to BOOT_SECONDS. An error from the
-- programs, the time limit or a failed package check marks that check x
-- and raises the reason; the record keeps VERIFYING_BOOT, so the next start
-- runs the checks again.
function Recovery.verifyBoot(record,...)
    record.bootAttempts=(record.bootAttempts or 0)+1
    saveRecord(record)
    local checks={{text="Core programs started"},{text="Core identity valid: #"..record.coreID.." core"},
        {text="Package check"}}
    local elapsed=0
    os.__amaryllisRuntime=nil
    local chunk=assert(loadfile(NEXT_STARTUP,nil,_ENV))
    local args=table.pack(...)
    local parent=term.current()
    local width,height=parent.getSize()
    local hidden=window.create(parent,1,1,width,height,false)
    local core=coroutine.create(function() return chunk(table.unpack(args,1,args.n)) end)
    local filter
    -- Summary: Resume core's programs with one event while the hidden window is the terminal; false and the error on failure.
    local function resume(...)
        local previous=term.redirect(hidden)
        local ok,result=coroutine.resume(core,...)
        term.redirect(previous)
        if not ok then return false,result end
        filter=result
        return true
    end
    local failure
    local started,issue=resume()
    if started then
        checks[1].state="done"
    else
        checks[1].state="stopped"
        failure="CORE STOPPED: "..tostring(issue)
    end
    local timer=os.startTimer(1)
    while not failure do
        if coreStarted(record.coreID) then
            checks[2].state="done"
            checks[3].state="active"
            bootScreen(record,checks,elapsed)
            local ok,result,verifiedAll=pcall(Recovery.checkPackages)
            if ok then
                checks[3].state="done"
                checks[3].text="Package check: "..result
                record.packageSource=result
                record.webLibraryVerified=verifiedAll==true
                break
            end
            checks[3].state="stopped"
            failure="PACKAGES UNAVAILABLE: "..tostring(result)
        elseif elapsed>=BOOT_SECONDS then
            checks[2].state="stopped"
            failure="CORE DID NOT START WITHIN "..BOOT_SECONDS.." S"
        else
            checks[2].state="active"
            bootScreen(record,checks,elapsed)
            local event=table.pack(os.pullEventRaw())
            if event[1]=="timer" and event[2]==timer then
                elapsed=elapsed+1
                timer=os.startTimer(1)
            end
            if coroutine.status(core)=="suspended" and (filter==nil or filter==event[1] or event[1]=="terminate") then
                local ok,why=resume(table.unpack(event,1,event.n))
                if not ok then
                    checks[1].state="stopped"
                    failure="CORE STOPPED: "..tostring(why)
                end
            end
        end
    end
    bootScreen(record,checks,elapsed)
    if failure then error(failure,0) end
    record.phase="COMPLETE"
    saveRecord(record)
end

-- Section: Completion | State reader request, cleanup and startup handover.

-- Summary: Ask the state reader over core's wired modem to update itself from the new release.
-- Returns one or two screen lines. The request goes out up to 3 times with a
-- 5 second wait for the acknowledgement each time.
function Recovery.pushStateUpdate(id,marker,onStaged)
    local deployment=readJSON("/installer/web/deployment.json")
    local reader=deployment and type(deployment.computers)=="table" and deployment.computers.state
    if type(reader)~="table" or type(reader.id)~="number" then return {"No state reader is assigned."},"UNASSIGNED" end
    local modem,wiredSide
    for _,name in ipairs(peripheral.getNames()) do
        if peripheral.getType(name)=="modem" and peripheral.wrap then
            local ok,candidate=pcall(peripheral.wrap,name)
            if ok and type(candidate)=="table" and type(candidate.isWireless)=="function" and not candidate.isWireless() then
                modem,wiredSide=candidate,name
                break
            end
        end
    end
    if not modem then return {"State reader #"..reader.id.." not reached:","core has no wired modem."},"OFFLINE" end
    pcall(modem.open,CORE_CHANNEL)
    local token=marker.repairToken
    local prefix="State reader #"..reader.id
    if token and marker.readerID~=reader.id then return {"State assignment changed."},"FAILED" end
    local staged=false
    -- A staged request reboots into setup. Never send another reinstall
    -- during that boot; only its matching commit receipt counts as repaired.
    for _=1,3 do
        modem.transmit(STATE_CHANNEL,CORE_CHANNEL,{protocol=STATE_PROTOCOL,kind="state_update",sender=id,
            target=reader.id,base=marker.base,releaseId=marker.releaseId,repairToken=token})
        local deadline=os.clock()+5
        while os.clock()<deadline do
            local timer=os.startTimer(.5)
            local event,side,channel,reply,packet=os.pullEvent()
            if event~="timer" or side~=timer then pcall(os.cancelTimer,timer) end
            if event=="modem_message" and channel==CORE_CHANNEL and type(packet)=="table" and
                (not token or side==wiredSide and reply==STATE_CHANNEL) and
                packet.protocol==STATE_PROTOCOL and packet.sender==reader.id and
                packet.target==id and packet.releaseId==marker.releaseId then
                if packet.kind=="state_update_result" and token and packet.repairToken==token then
                    if packet.ok==true then return {prefix.." installed the release."},"DONE" end
                    return {prefix.." could not update:",tostring(packet.error)},"FAILED"
                elseif not staged and packet.kind=="state_update_ack" and
                    (not token or packet.repairToken==token or packet.repairToken==nil) then
                    if packet.ok~=true then return {prefix.." could not update:",tostring(packet.error)},"FAILED" end
                    if not token or packet.repairToken==nil then return {prefix.." is updating itself."},"STAGED" end
                    staged=true
                    deadline=os.clock()+120
                    if onStaged then onStaged() end
                end
            end
        end
        if staged then return {prefix.." install unconfirmed.","Check the state reader screen."},"NO ACK" end
    end
    return {prefix.." did not answer.","Run the loader there and choose 4."},"NO ACK"
end

-- Summary: Total bytes of the files under path, at any depth.
local function folderBytes(path)
    if not fs.isDir(path) then return fs.exists(path) and fs.getSize(path) or 0 end
    local total=0
    for _,name in ipairs(fs.list(path)) do total=total+folderBytes(fs.combine(path,name)) end
    return total
end

-- Summary: Close a confirmed update (COMPLETE) and return the lines for the completion screen.
-- Removes obsolete stores or stores fully verified against the web release, asks
-- the state reader once, deletes the disk's update folder when the disk is
-- present, puts the new startup in place and removes core's update folder.
function Recovery.complete(record)
    local library=readFile("/installer/library.json")
    local store=readFile("/installer/local-library/catalog.json")
    if store and (store~=library or record.webLibraryVerified==true) then
        record.storeFreed=folderBytes("/installer/local-library")
        saveRecord(record)
        fs.delete("/installer/local-library")
    end
    if not record.stateLines then
        record.stateLines=Recovery.pushStateUpdate(record.coreID,record)
        saveRecord(record)
    end
    clearDisk(record)
    local nextStartup=readFile(NEXT_STARTUP)
    if not matches(nextStartup,record.startup.new) then error("STAGED FILE DAMAGED: "..NEXT_STARTUP,0) end
    writeStartup(nextStartup)
    fs.delete(FOLDER)
    local lines={"Release "..tostring(record.releaseId),
        "Packages: "..tostring(record.packageSource or "core's package source").." (checked)"}
    if record.storeFreed then lines[#lines+1]="Package store removed: "..mb(record.storeFreed).." freed" end
    for _,text in ipairs(record.stateLines) do lines[#lines+1]=text end
    lines[#lines+1]="Settings, calibration and assignments kept."
    return lines
end

-- Summary: Show UPDATE COMPLETE: SAFE TO REMOVE DISK with every phase done and the completion lines, then count down 5 s.
local function completeScreen(record,lines)
    local _,to=labels(record)
    header("UPDATE COMPLETE: SAFE TO REMOVE DISK",GREEN,nil,to)
    phaseList(record,"done")
    for i,text in ipairs(lines) do line(9+i," "..text,WHITE) end
    Recovery.countdown(5)
end

-- Section: Boot | Phase dispatch and the recovery screen.

-- Summary: Show the previous release restored, then count down 5 s.
local function restoredScreen(record)
    local from=labels(record)
    message("PREVIOUS RELEASE RESTORED",{" Core runs "..from.." again."," SAFE TO REMOVE DISK."},YELLOW,5)
end

-- Summary: Phase-list note for the record's current phase: files done for APPLYING / RESTORING, the attempt for VERIFYING BOOT.
local function phaseNote(record)
    if record.phase=="APPLYING" then return record.applied.."/"..#record.files.." files" end
    if record.phase=="RESTORING" then return record.restored.."/"..#record.files.." files" end
    if record.phase=="VERIFYING_BOOT" then return "attempt "..tostring(record.bootAttempts) end
    return nil
end

-- Summary: Show a stopped transaction with the actions its phase allows; acts on the choice.
-- Rows: 1 title, 2 release labels, 4-8 phases (the stopped one x), 10-11 the
-- reason, 12 the file it stopped before, 15-16 actions.
-- PREPARING/READY: Enter retries, C cancels (programs unchanged).
-- APPLYING/VERIFYING_BOOT: Enter retries, R restores the previous files.
-- RESTORING/COMPLETE: Enter retries. A disk insertion also retries.
local function stopped(record,issue)
    record.lastIssue=tostring(issue)
    pcall(saveRecord,record)
    local cancel=record.phase=="PREPARING" or record.phase=="READY"
    local restore=record.phase=="APPLYING" or record.phase=="VERIFYING_BOOT"
    while true do
        local from,to=labels(record)
        header("CORE UPDATE STOPPED | CORE #"..record.coreID,RED,from,to)
        phaseList(record,"stopped",phaseNote(record))
        local rows=wrap(tostring(issue),term.getSize()-1)
        for i=1,math.min(#rows,2) do line(9+i," "..rows[i],RED) end
        local counter=record.phase=="APPLYING" and record.applied or record.phase=="RESTORING" and record.restored
        local nextEntry=counter and record.files[counter+1]
        if nextEntry then line(12," Stopped before "..nextEntry.path,LIGHT) end
        line(15," Enter: retry",WHITE)
        if cancel then line(16," C: cancel; core keeps its current programs",WHITE) end
        if restore then line(16," R: restore the previous release from disk #"..tostring(record.disk.id),WHITE) end
        local event,a=os.pullEvent()
        if (event=="key" and a==keys.enter) or event=="disk" then os.reboot() end
        if event=="char" and a:lower()=="c" and cancel and confirm("Cancel the update?") then
            Recovery.cancel(record)
            message("UPDATE CANCELLED",{" Core keeps its current programs."," Core restarts."},YELLOW,5)
            os.reboot()
        end
        if event=="char" and a:lower()=="r" and restore and confirm("Restore the previous release?") then
            local ok,why=pcall(Recovery.restore,record)
            if ok then
                restoredScreen(record)
                os.reboot()
            end
            issue=why
            record.lastIssue=tostring(why)
            restore=false
        end
    end
end

-- Summary: Run the open transaction's next phase at boot; every phase ends in a restart.
-- READY/APPLYING replace the files and restart into VERIFYING_BOOT, which
-- starts core once under supervision; COMPLETE closes the update and shows
-- UPDATE COMPLETE: SAFE TO REMOVE DISK; RESTORING continues a restore.
-- Any error opens the recovery screen with the phase's actions.
function Recovery.boot(...)
    local record=readRecord()
    if not record then
        -- The record is gone: core's previous startup goes back when it is still here.
        local previous=readFile(PREVIOUS_STARTUP)
        if not previous then
            printError("Core update record missing; /startup.lua runs "..LAUNCHER)
            return
        end
        writeStartup(previous)
        fs.delete(FOLDER)
        os.reboot()
    end
    local ok,issue=pcall(function(...)
        if record.phase=="READY" or record.phase=="APPLYING" then
            Recovery.apply(record)
            os.reboot()
        elseif record.phase=="VERIFYING_BOOT" then
            Recovery.verifyBoot(record,...)
            os.reboot()
        elseif record.phase=="COMPLETE" then
            completeScreen(record,Recovery.complete(record))
            os.reboot()
        elseif record.phase=="RESTORING" then
            Recovery.restore(record)
            restoredScreen(record)
            os.reboot()
        else
            error("PREPARATION DID NOT FINISH",0)
        end
    end,...)
    if not ok then return stopped(record,issue) end
end

if mode=="library" then return Recovery end
return Recovery.boot(...)
