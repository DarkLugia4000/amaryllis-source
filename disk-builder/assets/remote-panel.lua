-- Amaryllis remote vessel management. The builder includes the shared pocket pixel font.
local App={};App.__index=App
local WHITE,GRAY,LIGHT,BLACK,YELLOW=1,128,256,32768,16
local POCKET={home=true,systems=true,altitude=true,ap=true,core=true,destination=true,route=true,review=true,issues=true}
local ISSUE_PAGE_ROWS=8
local MANAGEMENT={
    manage_altitude="SET ALTITUDE",
    manage_start="START SYSTEMS",manage_pause="PAUSE SYSTEMS",manage_resume="RESUME SYSTEMS",
    manage_stop="STOP SYSTEMS",manage_anchor="ENGAGE ANCHOR",manage_release="RELEASE ANCHOR",
    update_check="CHECK FOR UPDATE",update_install="INSTALL CORE UPDATE"
}
if PocketPixels then
    PocketPixels.width,PocketPixels.height=156,180
    PocketPixels.name="POCKET"
    PocketPixels.palette[10]=0xC593E7
    PocketPixels.colors.light=8
end
local function clean(v)return tostring(v==nil and "--"or v):gsub("[%c]"," ")end
local function finite(n)return type(n)=="number"and n==n and math.abs(n)<math.huge end
local function copy(v)if type(v)~="table"then return v end;local t={};for k,x in pairs(v)do t[k]=copy(x)end;return t end
local function readJSON(path)
    local h=fs.open(path,"r");if not h then return nil end
    local raw=h.readAll();h.close();return textutils.unserializeJSON(raw)
end
local function age(n)return finite(n)and string.format("%.1fs",math.max(0,n))or"--"end
-- Purpose: Wrap display text to the available character width.
local function wrap(text,width)
    text=clean(text);local out={}
    while #text>width do
        local at=text:sub(1,width+1):match("^.*() ")
        if not at or at<width/2 then at=width+1 end
        out[#out+1]=text:sub(1,at-1);text=text:sub(at):gsub("^ +","")
    end
    out[#out+1]=text;return out
end
function App.new(cfg)
    assert(type(cfg)=="table"and cfg.schemaVersion==1 and type(cfg.coreID)=="number"and
        type(cfg.token)=="string"and type(cfg.pairID)=="string"and cfg.protocol=="amaryllis.remote.v1","Invalid remote pairing")
    local form={name="Remote CMD",cruiseSpeed=3}
    return setmetatable({cfg=cfg,page="home",focus={},offsets={},cache={},nav={},form=form,sequence=0,
        online=false,notice="Connecting...",links={},releaseAnchor=false},App)
end
-- Purpose: Discover and open the paired remote's network interfaces.
function App:modems()
    local found=false
    for _,name in ipairs(peripheral.getNames())do if peripheral.hasType(name,"modem")then
        local m=peripheral.wrap(name);local ok,wireless=pcall(m.isWireless)
        if ok and wireless then rednet.open(name);found=true end
    end end
    return found
end
-- Purpose: Send a correlated authenticated packet to the paired core.
function App:send(action,extra)
    if self.pending then return false end
    if (action=="status"or action=="remote_status")and self.readAfter and os.clock()<self.readAfter then
        self:deferRead(self.readAfter-os.clock());return false
    end
    if self.readTimer then os.cancelTimer(self.readTimer);self.readTimer=nil end
    if not self:modems()then self.online=false;self.linkFailed=true;self.notice="Attach wireless modem";return false end
    self.sequence=self.sequence+1
    local id=os.getComputerID()..":"..os.epoch("utc")..":"..self.sequence
    local p={v=1,pairID=self.cfg.pairID,token=self.cfg.token,requestID=id,sentAt=os.epoch("utc"),boot=self.boot,action=action}
    for k,v in pairs(extra or {})do p[k]=v end
    rednet.send(self.cfg.coreID,p,self.cfg.protocol)
    self.pending={id=id,action=action,page=p.page,at=os.clock()};self.timeout=os.startTimer(5)
    return true
end
function App:statusPage()
    local pages={overview="OVERVIEW",lift="LIFT",propulsion="PROPULSION",navigation="NAVIGATION",
        computers="FLEET",computer="FLEET",errors="FLEET",details="FLEET",related="FLEET",logs="LOGS"}
    return pages[self.page]
end
function App:deferRead(delay)
    if not self.readTimer then self.readTimer=os.startTimer(math.max(.05,delay or .3))end
end
-- Purpose: Request the active cached status view at the allowed read cadence.
function App:poll()
    if self.pending then return end
    if not self.boot then self:send("hello")
    elseif self.command then self:send("remote_result",{commandID=self.command.id})
    elseif POCKET[self.page] then
        local core=self.page=="core" or self.review and self.review.origin=="core"
        self:send("remote_status",core and {view="core"} or nil)
    else
        -- Presentation reads cached publications. Ship work keeps its existing priority.
        local page=self:statusPage()
        if page then self:send("status",{page=page})
        elseif not self.lastReply or os.clock()-self.lastReply>=2 then self:send("status",{page="OVERVIEW"})end
    end
end
function App:choose(page)
    if page~="review" then self.review=nil end
    self.page=page;self.links={};self.result=nil
    local target=self:statusPage()
    -- Navigation is local; related views share the same cached fleet reply.
    if not self.boot or not self.command and(target and not self.cache[target] or
        POCKET[page] and (not self.navAt or page=="core"))then self:poll()end
end
function App:back()
    if self.editor then self.editor=nil;return end
    if self.page=="issues" then self:choose(self.issueOrigin or "home");return end
    if self.page=="review" and self.review then
        local origin=self.review.origin
        self.review=nil;self:choose(origin);return
    end
    local parents={overview="status",lift="status",propulsion="status",navigation="status",computer="computers",
        computers="core",tools="core",logs="tools",errors="computer",details="computer",related="computer",
        altitude="systems",destination="ap",review="ap",route="ap",connection="tools"}
    self:choose(parents[self.page]or"home")
end

-- Summary: Give an operator command priority over an outstanding read-only poll.
function App:yieldRead()
    local pending=self.pending
    if pending and (pending.action=="remote_status" or pending.action=="status") then
        os.cancelTimer(self.timeout)
        self.pending=nil
    end
end

-- Summary: Determine whether the pocket has a current authoritative status reply.
function App:freshStatus()
    return self.online and self.boot and self.navAt and os.clock()-self.navAt<=6 and self.nav.coreAlive==true
end

-- Summary: Combine the Core report and pocket link state into a status color and issue list.
-- toneOnly skips building entry text (still scanning for the worst tone),
-- for a caller that only needs the color, such as the header dot in draw().
function App:currentIssues(toneOnly)
    if not self.online then
        if self.lastReply or self.linkFailed then
            local reason=self.notice=="Attach wireless modem" and "WIRELESS MODEM MISSING" or "CORE LINK LOST"
            return {{text=reason,tone="red"}},"red"
        end
        return {{text="CONNECTING TO CORE",tone="yellow"}},"yellow"
    end
    if not self:freshStatus() or type(self.nav.issues)~="table" then
        return {{text="WAITING FOR CORE STATUS",tone="yellow"}},"yellow"
    end
    local issues,tone={},"green"
    for i,entry in ipairs(self.nav.issues) do
        if i>16 then break end
        if type(entry)=="table" and type(entry.text)=="string" and entry.text~="" then
            local color=entry.tone=="red" and "red" or "yellow"
            if color=="red" or tone=="green" then tone=color end
            if not toneOnly then issues[#issues+1]={text=entry.text:sub(1,180),tone=color} end
        end
    end
    local update=self.nav.update
    if type(update)=="table" and update.phase=="FAILED" then
        if tone=="green" then tone="yellow" end
        if not toneOnly then issues[#issues+1]={text="CORE UPDATE: "..clean(update.reason):sub(1,156),tone="yellow"} end
    end
    return issues,tone
end

-- Summary: Bind a command review to the current Core session and onboard revision.
function App:openReview(action,fields)
    if not self:freshStatus() or not self.nav.access or self.command then return end
    self.review={action=action,origin=self.page,session=self.nav.session,revision=self.nav.pilotRevision,
        fields=fields}
    if action=="update_check" then self:confirm();return end
    self.page="review"
    self.focus.review=2
    self.result=nil
end

-- Summary: Send a reviewed command once and follow its Core result.
function App:confirm()
    local review=self.review
    if not review or not self:freshStatus() or not self.nav.access or
        self.nav.session~=review.session or self.nav.pilotRevision~=review.revision then
        self.result="ONBOARD AUTHORITY CHANGED";return
    end
    self:yieldRead()
    if self.pending or self.command then self.result="WAIT FOR CURRENT REQUEST";return end
    self.sequence=self.sequence+1
    local id=os.getComputerID()..":"..os.epoch("utc")..":"..self.sequence
    local fields=review.fields or {}
    if self:send(review.action,{commandID=id,coreSession=review.session,pilotRevision=review.revision,
        destination=fields.destination,releaseAnchor=fields.releaseAnchor,releaseId=fields.releaseId,
        previousY=fields.previousY,targetY=fields.targetY,altitudeMode=fields.altitudeMode}) then
        self.command={id=id,session=review.session,action=review.action}
        if review.action=="update_install" then self.installRelease=fields.releaseId end
        if review.action=="ap_send" then self.releaseAnchor=false end
        self.page=MANAGEMENT[review.action] and review.origin or "ap"
        if review.action=="manage_altitude" then self.page="systems" end
        self.review=nil
        self.result="WAITING FOR CORE"
    end
end
-- Purpose: Validate entered destination fields and open the command review.
function App:startReview(cancel)
    if self.command then self.result="WAIT FOR CURRENT REQUEST";return end
    local n=self.nav
    if not self:freshStatus() or not n.session then self.result="CONNECT TO CORE FIRST";return end
    if not n.access then self.result="REMOTE ACCESS REQUIRED";return end
    if cancel then
        if not n.owned then self.result="NO ROUTE OWNED BY THIS REMOTE";return end
    else
        if n.active then self.result="ACTIVE ROUTE CANNOT BE REPLACED";return end
        local f=self.form
        if not finite(f.x)or not finite(f.z)or math.abs(f.x)>30000000 or math.abs(f.z)>30000000 then self.result="ENTER VALID DESTINATION X/Z";return end
        if not finite(f.altitude)or f.altitude< -64 or f.altitude>320 then self.result="ENTER ALTITUDE -64 TO 320";return end
        if not finite(f.cruiseSpeed)or f.cruiseSpeed<.1 or f.cruiseSpeed>30 then self.result="ENTER SPEED 0.1 TO 30";return end
    end
    self:openReview(cancel and "ap_cancel" or "ap_send",
        not cancel and {destination=copy(self.form),releaseAnchor=self.releaseAnchor} or nil)
end
function App:computer()
    local item=self.cache.FLEET
    for _,c in ipairs(item and item.data.computers or{})do if c.role==self.selected then return c end end
end
function App:reportAge(c)
    local cached=self.cache.FLEET
    return finite(c.age)and c.age+math.max(0,os.clock()-(cached and cached.at or os.clock()))or nil
end
-- Summary: Verify that the altitude draft still describes the same selector and hold mode.
-- A pilot edit, reboot, launch or AP takeover requires a fresh review.
local function currentSelection(n,fields)
    return fields and n.altitudeMode~=nil and fields.altitudeMode==n.altitudeMode and
        finite(n.selectedAltitude) and fields.previousY==n.selectedAltitude
end

-- Summary: Check a staged world Y against Core's reported limits before review.
function App:reviewAltitude()
    local n=self.nav
    local y=self.form.selectedY
    if not n.altitudeMode then self.result=n.altitudeBlock or "ALTITUDE UNAVAILABLE";return end
    if not finite(y) or not finite(n.minimumY) or not finite(n.maximumY) or
        y<n.minimumY or y>n.maximumY then self.result="OUTSIDE ALTITUDE LIMITS";return end
    self:openReview("manage_altitude",{previousY=n.selectedAltitude,targetY=y,altitudeMode=n.altitudeMode})
end

-- Purpose: Handle the selected remote page entry or operation.
function App:activate(action)
    if action=="issues" then
        if self.page=="issues" then self:back();return end
        self.issueOrigin=self.page=="review" and self.review and self.review.origin or self.page
        self.offsets.issues=0
        self:choose("issues")
    elseif action=="issues-next" or action=="issues-previous" then
        local direction=action=="issues-next" and 1 or -1
        self.offsets.issues=math.max(0,(self.offsets.issues or 0)+direction*ISSUE_PAGE_ROWS)
    elseif action=="go:altitude" then
        self.form.selectedY=self.nav.selectedAltitude
        self:choose("altitude")
    elseif action:sub(1,5)=="step:" then
        local delta=tonumber(action:sub(6))
        local n=self.nav
        if not self.command and finite(delta) and finite(self.form.selectedY) and
            finite(n.minimumY) and finite(n.maximumY) then
            local y=self.form.selectedY+delta
            self.form.selectedY=math.max(n.minimumY,math.min(n.maximumY,y))
            self.result=nil
        end
    elseif action=="manage_altitude" then
        self:reviewAltitude()
    elseif MANAGEMENT[action] then
        local update=action=="update_install" and self.nav.update
        self:openReview(action,update and {releaseId=update.releaseId,label=update.label} or nil)
    elseif action:sub(1,3)=="go:"then self:choose(action:sub(4))
    elseif action:sub(1,9)=="computer:"then self.selected=action:sub(10);self:choose("computer")
    elseif action:sub(1,5)=="edit:"then
        if self.command then self.notice="Wait for command result";return end
        local k=action:sub(6)
        self.editor={key=k,buffer=k=="selectedY" and "" or self.form[k] and tostring(self.form[k]) or ""}
    elseif action=="back"then self:back()
    elseif action=="review"then self:startReview(false)
    elseif action=="cancel-route"then self:startReview(true)
    elseif action=="confirm"then self:confirm()
    elseif action=="anchor"then if not self.command then self.releaseAnchor=not self.releaseAnchor end
    elseif action=="refresh"then self:poll()
    elseif action=="reconnect"then
        if self.pending then os.cancelTimer(self.timeout)end
        self.pending=nil;self.boot=nil;self.online=false;self.review=nil;self.notice="Reconnecting...";self:poll()
    elseif action=="admin"and fs.exists("/admin.lua")then
        shell.run("/admin.lua")
        if self.pending then os.cancelTimer(self.timeout)end
        self.pending=nil;self.boot=nil;self.online=false;self:poll()
    end
end

-- Summary: Draw the same pocket control layout in CC graphics or on a text terminal.
function App:drawPocket()
    local w,h=term.getSize()
    local n=self.nav
    self.links={}
    if w<26 or h<19 then
        term.setCursorPos(1,1);term.clear();term.write("Pocket needs 26 x 19")
        return
    end
    local frame
    if PocketPixels and not self.graphicsFailed and type(term.drawPixels)=="function" and
        type(term.setGraphicsMode)=="function" then
        local pw,ph=term.getSize(1)
        if pw==156 and ph==180 then
            frame=PocketPixels.new()
            self.pocketRenderer=self.pocketRenderer or {monitor=term}
        end
    end
    local function draw()
        local palette={white=WHITE,black=BLACK,gray=GRAY,light=LIGHT,cyan=512,green=32,purple=1024,red=16384,yellow=YELLOW}
        local surface=frame and 20 or h
        if not frame then
            term.setBackgroundColor(BLACK);term.setTextColor(WHITE);term.clear();term.setCursorBlink(false)
        end
        local function put(x,y,value,span,tone,fill,scale)
            local label=clean(value)
            if frame then
                if fill then frame:rect((x-1)*6,(y-1)*9,span*6,9,fill) end
                frame:text((x-1)*6,(y-1)*9+1,label,tone or "white",scale,span*6)
            else
                term.setCursorPos(x,y)
                term.setTextColor(palette[tone] or WHITE);term.setBackgroundColor(palette[fill] or BLACK)
                term.write((label..string.rep(" ",span)):sub(1,span))
            end
        end
        local function line(y,label,tone)
            put(2,y,label,24,tone)
        end
        local function half(y,label,value,tone)
            local right=clean(value):sub(1,17)
            put(2,y,label,24-#right,"light")
            put(26-#right,y,right,#right,tone)
        end
        local function button(y,label,action,tone,available,x,span,active)
            x,span=x or 2,span or 24
            local outlined=frame and available and not tone and not active
            local px,py,pw,ph=(x-1)*6,(y-1)*9,span*6,9
            if frame and y==surface then py,ph=frame.height-16,14
            elseif outlined then py,ph=py-1,ph+2 end
            local index=#self.links+1
            if available then
                self.links[index]={x=x,y=y,w=span,label=label,action=action,pixelTop=py,pixelHeight=ph}
            end
            local focus=available and self.focus[self.page]==index
            local fill=available and (tone or "gray")
            if active then fill="white"
            elseif focus then fill=tone and "white" or "light" end
            local fg=fill and (fill=="gray" and "white" or "black") or "light"
            if frame then
                if fill then frame:rect(px,py,pw,ph,fill,outlined) end
                frame:center(px,py+math.floor((ph-7)/2),pw,label,outlined and "white" or fg)
            else
                local indent=math.max(0,math.floor((span-#label)/2))
                put(x,y,string.rep(" ",indent)..label,span,fg,fill)
            end
        end
        local function statusValue(number,sign)
            if not finite(number) then return "--" end
            return string.format(sign and "%+.1f" or "%.1f",number)
        end
        local online=self:freshStatus()
        local issues,indicator=self:currentIssues(self.page~="issues")
        local busy=self.command~=nil
        local canCommand=online and n.access and not busy
        if self.page=="systems" then canCommand=canCommand and n.flightAllowed~=false
        elseif self.page=="core" then canCommand=canCommand and n.coreAllowed~=false
        elseif self.page=="ap" or self.page=="route" or self.page=="destination" or self.page=="altitude" then
            canCommand=canCommand and n.navAllowed~=false
        end
        local phase=n.systems or "--"
        local update=n.update or {}
        local core=n.core or {}
        local installed=self.installRelease~=nil and self.installRelease==core.releaseId
        put(1,1," A.E.V. AMARYLLIS",26,"white","gray")
        line(2,"REMOTE / CORE "..self.cfg.coreID,"light")
        if self.page=="home" then
            line(4,online and "VESSEL STATUS" or "VESSEL / LAST REPORT","cyan")
            put(2,6,"SPEED B/S",12,"light")
            put(14,6,"ALTITUDE Y",12,"light")
            put(2,7,statusValue(n.speed),12,nil,nil,2)
            put(14,7,statusValue(n.altitude),12,nil,nil,2)
            line(10,"WORLD POSITION","cyan")
            half(11,"X",statusValue(n.x,true));half(12,"Z",statusValue(n.z,true))
            half(14,"SYSTEMS",phase,phase=="READY" and "green" or "yellow")
            half(15,"AP / ANCHOR",(n.active and clean(n.state) or "OFF").." / "..
                (n.digitalAnchor and "ON" or "OFF"),"purple")
            button(16,"STATUS DETAILS","go:status",nil,true)
        elseif self.page=="issues" then
            line(4,"CURRENT ISSUES","cyan")
            local issueLines={}
            for _,issue in ipairs(issues) do
                for _,fragment in ipairs(wrap(issue.text,24)) do
                    issueLines[#issueLines+1]={text=fragment,tone=issue.tone}
                end
            end
            local last=math.max(0,math.floor((#issueLines-1)/ISSUE_PAGE_ROWS)*ISSUE_PAGE_ROWS)
            local offset=math.min(last,self.offsets.issues or 0)
            self.offsets.issues=offset
            if #issueLines==0 then line(6,"STATUS CLEAR","green") end
            for i=1,ISSUE_PAGE_ROWS do
                local issue=issueLines[offset+i]
                if issue then line(5+i,issue.text,issue.tone) end
            end
            if last>0 then
                button(14,"<","issues-previous",nil,offset>0,2,4)
                put(10,14,(math.floor(offset/ISSUE_PAGE_ROWS)+1).." / "..(last/ISSUE_PAGE_ROWS+1),8,"light")
                button(14,">","issues-next",nil,offset<last,22,4)
            end
            button(16,"< BACK","back",nil,true)
        elseif self.page=="systems" then
            line(4,"VESSEL SYSTEMS","cyan")
            half(6,"STATE",phase,phase=="READY" and "green" or "yellow")
            half(7,n.airborne and "AIRBORNE Y" or "CURRENT Y",statusValue(n.altitude))
            half(8,"SELECTED Y",statusValue(n.selectedAltitude),"yellow")
            if not n.access and online then line(9,"REMOTE ACCESS REQUIRED","yellow") end
            button(10,"SET ALTITUDE","go:altitude",nil,online)
            if phase=="PAUSED" then button(12,"RESUME SYSTEMS","manage_resume","cyan",canCommand)
            elseif phase=="READY" then button(12,"PAUSE SYSTEMS","manage_pause","cyan",canCommand and n.airborne)
            elseif not n.systemsActive and phase~="PAUSING" then button(12,"START SYSTEMS","manage_start","cyan",canCommand)
            end
            button(14,"STOP SYSTEMS","manage_stop","red",canCommand and phase~="STOPPING" and
                (n.systemsActive or phase=="PAUSED" or phase=="PAUSING"))
        elseif self.page=="ap" or self.page=="route" then
            line(4,"NAVIGATION","cyan")
            half(6,"AUTOPILOT",n.active and clean(n.state) or "OFF","purple")
            if n.active then
                half(7,"ROUTE OWNER",n.owned and "THIS REMOTE" or "OTHER")
                half(8,"DISTANCE",statusValue(n.distance).." B")
                if n.destination then
                    half(9,"TARGET X",statusValue(n.destination.x,true))
                    half(10,"TARGET Z",statusValue(n.destination.z,true))
                end
                half(11,"TARGET Y",statusValue(n.selectedAltitude),"yellow")
                button(12,"DISENGAGE AP","cancel-route","red",canCommand and n.owned)
            else
                if online and not n.access then line(8,"REMOTE ACCESS REQUIRED","yellow") end
                button(10,"SET DESTINATION","go:destination","purple",canCommand)
                half(12,"ANCHOR",n.digitalAnchor and "ENGAGED" or "OFF",n.digitalAnchor and "green")
                button(14,n.digitalAnchor and "RELEASE ANCHOR" or "ENGAGE ANCHOR",
                    n.digitalAnchor and "manage_release" or "manage_anchor","cyan",canCommand)
            end
        elseif self.page=="altitude" then
            line(4,"ALTITUDE CONTROL","cyan")
            half(5,"CURRENT Y",statusValue(n.altitude))
            half(6,"SELECTED Y",statusValue(n.selectedAltitude),"yellow")
            half(7,"V/S B/S",statusValue(n.verticalSpeed,true))
            local ready=canCommand and n.altitudeMode~=nil
            half(8,"LIMITS Y",clean(n.minimumY).." TO "..clean(n.maximumY),"light")
            button(10,"TARGET Y  "..clean(self.form.selectedY),"edit:selectedY",nil,ready)
            for i,delta in ipairs({-10,-1,1,10}) do
                button(12,string.format("%+d",delta),"step:"..delta,nil,ready,2+(i-1)*6,5)
            end
            button(14,n.altitudeMode=="PRESET" and "REVIEW PRESET" or "REVIEW ALTITUDE",
                "manage_altitude","cyan",ready and finite(self.form.selectedY) and self.form.selectedY~=n.selectedAltitude)
            button(16,"< BACK","back",nil,true)
        elseif self.page=="destination" then
            line(4,"AP DESTINATION","cyan")
            for i,field in ipairs({{"X","x"},{"Z","z"},{"ALTITUDE Y","altitude"},{"SPEED B/S","cruiseSpeed"}}) do
                button(4+i*2,field[1].."  "..clean(self.form[field[2]]),"edit:"..field[2],nil,not busy)
            end
            if n.digitalAnchor then
                button(14,"RELEASE ANCHOR "..(self.releaseAnchor and "YES" or "NO"),"anchor",nil,not busy)
            end
            button(16,"REVIEW ROUTE","review","purple",canCommand)
        elseif self.page=="review" and self.review then
            local review=self.review
            local action=review.action
            if action=="update_check" or action=="update_install" then canCommand=canCommand and n.coreAllowed~=false
            elseif action=="manage_start" or action=="manage_pause" or action=="manage_resume" or action=="manage_stop" then
                canCommand=canCommand and n.flightAllowed~=false
            else canCommand=canCommand and n.navAllowed~=false end
            local management=MANAGEMENT[action]
            local fields=review.fields or {}
            local label,tone="CONFIRM","cyan"
            if management then
                line(4,management.."?","cyan")
            elseif action=="ap_cancel" then
                line(4,"DISENGAGE AUTOPILOT?","purple")
                label,tone="DISENGAGE AP","red"
            else
                local destination=fields.destination
                line(4,"SEND AP ROUTE?","purple")
                half(6,"WORLD X",destination.x);half(7,"WORLD Z",destination.z)
                half(8,"ALTITUDE Y",destination.altitude);half(9,"SPEED B/S",destination.cruiseSpeed)
                if n.digitalAnchor then half(11,"RELEASE ANCHOR",fields.releaseAnchor and "YES" or "NO","yellow") end
                label,tone="SEND ROUTE","purple"
            end
            if action=="manage_altitude" then
                half(6,"CURRENT Y",statusValue(n.altitude))
                half(7,"SELECTED Y",fields.previousY,"light")
                half(9,"NEW TARGET Y",fields.targetY,"yellow")
                label=fields.altitudeMode=="PRESET" and "SET STARTUP Y" or "SET ALTITUDE"
            elseif action=="manage_stop" then
                line(7,"MAIN LIFT WILL STOP","yellow");line(8,"LOW PROBE REMAINS","yellow")
                tone="red"
            elseif action=="manage_anchor" then
                half(7,"CURRENT X",statusValue(n.x,true));half(8,"CURRENT Z",statusValue(n.z,true))
            elseif action=="update_install" then
                line(7,"PUBLISHED BUILD","light");line(8,fields.label,"purple")
            end
            button(13,label,"confirm",tone,
                canCommand and review.session==n.session and review.revision==n.pilotRevision and
                (action~="manage_altitude" or currentSelection(n,fields)))
            button(15,"< BACK","back",nil,true)
        elseif self.page=="core" then
            line(4,"CORE MANAGEMENT","cyan")
            line(6,"INSTALLED","light");line(7,core.installed)
            line(8,"PUBLISHED","light");line(9,update.label or "--","purple")
            local diskLabel=core.disk and core.disk:gsub("amaryllis%-update","UPDATE")
            half(10,"UPDATE DISK",diskLabel,"light")
            half(11,"UPDATE",installed and "COMPLETE" or update.phase or "IDLE",installed and "green" or "yellow")
            local updating=update.phase=="CHECKING" or update.phase=="PREPARING" or update.phase=="REBOOTING"
            button(12,"CHECK FOR UPDATE","update_check",nil,canCommand and not updating)
            local interlock=core.imported==false and "IMPORT ASSIGNMENTS FIRST" or
                core.systems=="RUNNING" and "PAUSE OR STOP SYSTEMS" or
                core.disk and core.disk:sub(1,1)~="#" and "INSERT UPDATE DISK"
            button(14,"INSTALL UPDATE","update_install","cyan",canCommand and update.phase=="AVAILABLE" and not interlock)
            if interlock then self.coreNotice=interlock else self.coreNotice=nil end
            button(16,"FLEET","go:computers",nil,true,2,11)
            button(16,"TOOLS","go:tools",nil,true,15,11)
        end
        local notice=self.editor and ("EDIT: "..self.editor.buffer) or self.result
        if not notice and self.page=="altitude" and online then
            notice=not n.access and "REMOTE ACCESS REQUIRED" or n.altitudeBlock
        end
        if not notice and self.page=="systems" then notice=n.systemsReason end
        if self.page=="core" then notice=update.reason or notice or self.coreNotice end
        if not notice and not online and self.page~="issues" then notice=self.notice end
        local rows=wrap(notice or "",24)
        local noticeRow=surface-(frame and 3 or 2)
        line(noticeRow,rows[1] or "","yellow")
        if surface>=20 then line(noticeRow+1,rows[2] or "","yellow") end
        for i,tab in ipairs({{"VESSEL","home",7},{"SYS","systems",5},{"NAV","ap",4},{"CORE","core",5}}) do
            local current=self.review and self.page=="review" and self.review.origin or self.page
            if current=="issues" then current=self.issueOrigin end
            if current=="altitude" then current="systems" end
            if current=="route" or current=="review" or current=="destination" then current="ap" end
            button(surface,tab[1],"go:"..tab[2],nil,true,({2,10,16,21})[i],tab[3],current==tab[2])
        end
        -- Add the header last so the indicator never changes confirmation focus order.
        local index=#self.links+1
        self.links[index]={x=23,y=2,w=3,action="issues",pixelTop=8,pixelHeight=12}
        if frame then
            if self.focus[self.page]==index then frame:rect(135,8,15,12,"light",true) end
            for dy=-3,3 do
                local radius=math.floor(math.sqrt(12-dy*dy))
                frame:rect(143-radius,13+dy,2*radius+1,1,indicator)
            end
        else
            put(23,2," O ",3,indicator,self.focus[self.page]==index and "gray" or nil)
        end
    end
    draw()
    if frame then
        local ok,result=pcall(frame.flush,frame,self.pocketRenderer)
        if not ok or not result then
            self.graphicsFailed=true
            self:leaveGraphics()
            self:drawPocket()
        end
    end
end

-- Summary: Restore the text terminal before showing a diagnostic page or leaving the remote.
function App:leaveGraphics()
    if self.pocketRenderer then
        pcall(term.setGraphicsMode,0)
        self.pocketRenderer=nil
    end
end

-- Purpose: Render the current remote page from cached core replies.
function App:draw()
    if POCKET[self.page] then return self:drawPocket() end
    self:leaveGraphics()
    local w,h=term.getSize();self.links={}
    term.setBackgroundColor(GRAY);term.setTextColor(WHITE);term.clear();term.setCursorBlink(false)
    local function put(x,y,s,width,fg,bg)
        if y<1 or y>h or x>w then return end
        width=math.max(0,math.min(width or w-x+1,w-x+1))
        term.setCursorPos(x,y);term.setTextColor(fg or WHITE);term.setBackgroundColor(bg or GRAY)
        term.write((clean(s)..string.rep(" ",width)):sub(1,width))
    end
    local function button(y,label,action)
        if h==19 and y==16 then y=15 end
        if y>h-4 or y<4 then return end
        self.links[#self.links+1]={x=2,y=y,w=w-2,label=label,action=action}
    end
    local titles={home="HOME",status="STATUS",overview="OVERVIEW",lift="LIFT",propulsion="PROPULSION",navigation="NAVIGATION",
        computers="COMPUTERS",computer="COMPUTER",errors="ERRORS",details="DETAILS",related="RELATED LOGS",logs="LOGS",
        ap="AUTOPILOT",route="ROUTE PROGRESS",destination="DESTINATION",review="REVIEW",tools="TOOLS",connection="CONNECTION"}
    put(1,1,"AMARYLLIS / REMOTE",w,WHITE,BLACK)
    local reachable=self.lastReply and os.clock()>=self.lastReply and os.clock()-self.lastReply<=10
    put(2,2,reachable and ("CONNECTED #"..self.cfg.coreID) or "CORE UNREACHABLE",w-2,reachable and WHITE or YELLOW)
    if self.page~="home"then put(2,3,"< Back",7,BLACK,LIGHT)end
    put(self.page=="home"and 2 or 10,3,titles[self.page]or"REMOTE",w-(self.page=="home"and 2 or 10))
    -- Purpose: Render the visible entries for the current selection and scroll position.
    local function list(rows,first,last,key)
        first=first or 5;last=last or h-5;key=key or self.page
        local rendered={}
        for _,line in ipairs(rows)do for _,part in ipairs(wrap(line,w-3))do rendered[#rendered+1]=part end end
        local cap=math.max(1,last-first+1);local offset=math.max(0,math.min(math.max(0,#rendered-cap),self.offsets[key]or 0))
        self.offsets[key]=offset
        for i=1,cap do put(2,first+i-1,rendered[offset+i]or"",w-2)end
        if #rendered>cap then put(w-9,4,(offset+1).."/"..#rendered,8,LIGHT)end
    end
    -- Purpose: Resolve the cached status page and its source age.
    local function cached(page)
        local entry=self.cache[page]
        if not entry then return{"Waiting for core..."}end
        local rows={}
        if not self.online or os.clock()-entry.at>6 then rows[1]="STALE: last reported"end
        for _,s in ipairs(entry.data.lines or{})do rows[#rows+1]=s end
        return rows
    end
    if w<26 or h<19 then
        put(2,5,"Requires 26 x 19.",w-2);return
    elseif self.page=="status"then
        for i,item in ipairs({{"Overview","overview"},{"Lift","lift"},{"Propulsion","propulsion"},{"Navigation","navigation"}})do
            button(4+i*2,item[1].." >","go:"..item[2])
        end
    elseif self.page=="computers"then
        local entry=self.cache.FLEET;local rows=entry and entry.data.computers or{}
        local selected=self.focus.computers or 1;local cap=h-9
        local offset=self.offsets.computers or 0
        if selected<=offset then offset=selected-1 elseif selected>offset+cap then offset=selected-cap end
        offset=math.max(0,math.min(math.max(0,#rows-cap),offset));self.offsets.computers=offset
        if #rows==0 then list(cached("FLEET"))end
        for i=offset+1,math.min(#rows,offset+cap)do
            local c=rows[i]
            local state=c.state or"WAIT"
            if not self.online or entry and os.clock()-entry.at>6 then state="STALE"end
            local label=clean(c.name).." #"..clean(c.id)
            button(5+i-offset,label:sub(1,w-10)..string.rep(" ",math.max(1,w-10-#label))..state,"computer:"..c.role)
        end
        if #rows>cap then put(w-9,4,(offset+1).."-"..math.min(#rows,offset+cap).."/"..#rows,8,LIGHT)end
        self.totalComputers=#rows
        self.visibleOffset=offset
    elseif self.page=="computer"then
        local c=self:computer()
        if not c then list({"Waiting for computer report..."})
        else
            local reported=self.online and self.cache.FLEET and os.clock()-self.cache.FLEET.at<=6 and c.state~="STALE" and c.state~="WAIT"
            put(2,5,clean(c.name).." #"..clean(c.id),w-2)
            put(2,6,"State: "..(reported and clean(c.state)or"STALE"),w-2)
            put(2,7,(reported and"Program: "or"Last prog: ")..(c.running==nil and(c.reporting and"REPORTING"or"--")or c.running and"RUNNING"or"STOPPED"),w-2)
            put(2,8,(reported and"Hardware: "or"Last hw: ")..(c.hardware==nil and"--"or c.hardware and"AVAILABLE"or"UNAVAILABLE"),w-2)
            put(2,9,"Report: "..age(self:reportAge(c)).." ago",w-2)
            put(2,10,"Reply: "..(finite(c.reply)and string.format("%.0fms",c.reply*1000)or"--"),w-2)
            button(12,"Errors ("..#(c.errors or{})..") >","go:errors")
            button(14,"More details >","go:details")
            button(16,"Related logs >","go:related")
        end
    elseif self.page=="errors"or self.page=="details"or self.page=="related"then
        local c=self:computer()
        local rows=c and(self.page=="errors"and c.errors or self.page=="details"and c.details or c.logs)or{}
        if #rows==0 then rows={self.page=="errors"and"No reported errors."or"No related core log events."}end
        list(rows)
    elseif self.page=="tools"then
        button(6,"Refresh","refresh");button(8,"Reconnect","reconnect");button(10,"Connection details >","go:connection")
        if fs.exists("/admin.lua")then button(12,"Administration >","admin")end
        button(14,"Logs >","go:logs")
    elseif self.page=="connection"then
        list({"Core #"..self.cfg.coreID,"Link: "..(reachable and"CONNECTED"or"CORE UNREACHABLE"),
            "Last reply: "..(self.lastReply and age(os.clock()-self.lastReply)or"--"),
            "Round trip: "..(self.roundTrip and string.format("%.0fms",self.roundTrip*1000)or"--"),
            "Protocol: "..self.cfg.protocol})
    else
        local pages={overview="OVERVIEW",lift="LIFT",propulsion="PROPULSION",navigation="NAVIGATION",logs="LOGS"}
        list(cached(pages[self.page]or"OVERVIEW"))
    end
    local focus=math.max(1,math.min(#self.links,self.focus[self.page]or 1))
    if self.page=="computers"then focus=math.max(1,math.min(#self.links,(self.focus.computers or 1)-(self.visibleOffset or 0)))
    else self.focus[self.page]=focus end
    for i,link in ipairs(self.links)do put(link.x,link.y,(i==focus and"> "or"  ")..link.label,link.w,i==focus and BLACK or WHITE,i==focus and LIGHT or GRAY)end
    local message=self.editor and("Edit "..self.editor.key..": "..self.editor.buffer)or self.notice
    local rows=wrap(message or"",w-3)
    local neutral=({Connected=true,["Status received"]=true,["Updating status..."]=true,["Ready for destination"]=true,["Destination updated"]=true,["Review cancelled"]=true})[self.notice]
    local color=self.online and neutral and LIGHT or YELLOW
    for i=1,2 do put(2,h-3+i-1,rows[i]or"",w-2,color)end
    put(2,h,self.editor and"Enter save / Esc cancel"or"Arrows / Enter / Back",w-2,LIGHT)
end
-- Purpose: Handle remote keyboard and mouse navigation or destination editing.
function App:input(event,a,b,c)
    if event=="mouse_click"and a==1 and not self.editor then
        -- CC: Graphics supplies zero-based pixels. Footer height exceeds one text row.
        local pixelY
        if self.pocketRenderer and self.pocketRenderer.graphicsActive then
            pixelY=c
            b,c=math.floor(b/6)+1,math.floor(c/9)+1
        end
        if not POCKET[self.page] and c==3 and b>=2 and b<=8 then self:back();return end
        for _,link in ipairs(self.links) do
            local hitRow=c==link.y
            if pixelY then hitRow=pixelY>=link.pixelTop and pixelY<link.pixelTop+link.pixelHeight end
            if hitRow and b>=link.x and b<link.x+link.w then self:activate(link.action);return end
        end
    elseif self.editor then
        if event=="char"or event=="paste"then self.editor.buffer=(self.editor.buffer..tostring(a):gsub("[^%d%+%-%.eE]","")):sub(1,24)
        elseif event=="key"and a==keys.backspace then self.editor.buffer=self.editor.buffer:sub(1,-2)
        elseif event=="key"and a==keys.escape then self.editor=nil
        elseif event=="key"and a==keys.enter then
            local n=tonumber(self.editor.buffer)
            if finite(n)then self.form[self.editor.key]=n;self.editor=nil;self.review=nil;self.result=nil
            else self.result="ENTER A VALID NUMBER"end
        end
    elseif event=="key"then
        if a==keys.escape or a==keys.backspace or a==keys.left then if self.page~="home"then self:back()end
        elseif a==keys.tab and POCKET[self.page] and #self.links>0 then
            self.focus[self.page]=(self.focus[self.page] or 0)%#self.links+1
        elseif a==keys.up or a==keys.down then
            local delta=a==keys.down and 1 or -1
            if self.page=="computers"then self.focus.computers=math.max(1,math.min(self.totalComputers or 1,(self.focus.computers or 1)+delta))
            elseif #self.links>0 then self.focus[self.page]=math.max(1,math.min(#self.links,(self.focus[self.page]or 1)+delta))
            else self.offsets[self.page]=math.max(0,(self.offsets[self.page]or 0)+delta)end
        elseif a==keys.enter then
            local i=self.focus[self.page]or 1
            if self.page=="computers"then i=i-(self.visibleOffset or 0)end
            local link=self.links[i];if link then self:activate(link.action)end
        end
    elseif event=="mouse_scroll"then
        if self.page=="computers"then self.focus.computers=math.max(1,math.min(self.totalComputers or 1,(self.focus.computers or 1)+a))
        elseif self.page=="issues" then self.offsets.issues=math.max(0,(self.offsets.issues or 0)+a*ISSUE_PAGE_ROWS)
        else self.offsets[self.page]=math.max(0,(self.offsets[self.page]or 0)+a)end
    end
end
-- Purpose: Process network replies, timers and operator input for the remote application.
function App:event(event,a,b,c)
    if event=="rednet_message"and self.pending and a==self.cfg.coreID and c==self.cfg.protocol and type(b)=="table"and
        b.v==1 and b.coreID==self.cfg.coreID and b.requestID==self.pending.id and type(b.boot)=="string"then
        local pending=self.pending;os.cancelTimer(self.timeout);self.pending=nil
        self.lastReply=os.clock()
        if pending.action~="hello"and b.boot~=self.boot then
            self.boot=nil;self.online=false;self.review=nil
            if self.page=="review" then self.page="home" end
            self.notice="Core restarted; reconnecting"
        elseif not b.ok and pending.action=="status"and b.error=="Status requested too quickly"then
            -- A throttle reply proves connectivity; it is not a link failure.
            self.online=true;self.lastReply=os.clock()
            self.readAfter=os.clock()+math.max(.3,finite(b.retryAfterSeconds)and math.min(2,b.retryAfterSeconds)or .3)
            self.notice="Updating status...";self:deferRead(self.readAfter-os.clock())
        elseif not b.ok then
            self.online=false;self.notice=clean(b.error)
            if self.notice:find("reconnect",1,true)then self.boot=nil;self.review=nil end
        else
            self.online=true;self.lastReply=os.clock();self.roundTrip=math.max(0,os.clock()-pending.at)
            local d=type(b.data)=="table"and b.data or{}
            if pending.action=="hello"then self.boot=b.boot;self.navAt=nil;self.linkFailed=nil;self.notice="Connected";self:poll()
            elseif pending.action=="status"then
                self.cache[pending.page]={data=d,at=os.clock()-(finite(b.cachedAgeSeconds)and math.max(0,b.cachedAgeSeconds)or 0)};self.readAfter=os.clock()+.3
                if not self.command then self.notice="Status received"end
                local wanted=self:statusPage()
                if wanted and not self.cache[wanted]then self:deferRead(.3)end
            elseif pending.action=="remote_status"then
                d.core=d.core or (self.nav.session==d.session and self.nav.core or nil)
                self.nav=d;self.navAt=os.clock();self.readAfter=os.clock()+.3
                if self.form.altitude==nil and finite(d.selectedAltitude)then self.form.altitude=d.selectedAltitude end
                if self.review and self.review.action=="manage_altitude" and not currentSelection(d,self.review.fields) then
                    self.page=self.review.origin
                    self.review=nil
                    self.result=d.altitudeBlock or "ALTITUDE CHANGED; REVIEW AGAIN"
                elseif self.review and(not d.access or d.session~=self.review.session or d.pilotRevision~=self.review.revision)then
                    if self.page=="review" then self.page=self.review.origin end
                    self.review=nil;self.result="ONBOARD AUTHORITY CHANGED"
                elseif not self.review and not self.command then self.notice=d.apReason or d.reason or"Ready for destination"end
            else
                self.notice=clean(d.status)..": "..clean(d.reason)
                self.result=self.notice
                if d.status~="PENDING"then
                    if self.command and self.command.action=="update_install" and d.status=="REJECTED" then
                        self.installRelease=nil
                    end
                    if self.command and self.command.action and self.command.action:sub(1,7)=="update_" and
                        d.status=="ACCEPTED" then self.result=nil end
                    self.command=nil
                end
            end
        end
    elseif event=="timer"and a==self.timeout and self.pending then
        self.pending=nil;self.boot=nil;self.online=false;self.linkFailed=true;self.review=nil
        if self.page=="review" then self.page="home" end
        self.notice=self.command and"UNKNOWN: querying command result"or"STALE: no reply from core"
    elseif event=="timer"and a==self.readTimer then self.readTimer=nil;self:poll()
    elseif event=="timer"and a==self.refresh then self.refresh=os.startTimer(.5);self:poll()
    elseif event=="peripheral"then self:poll()
    else self:input(event,a,b,c)end
end
function App:run()
    self:poll();self.refresh=os.startTimer(.5);self:draw()
    local ok,issue=pcall(function()
        while true do
            local event,a,b,c=os.pullEvent()
            if event~="rednet_message" or (a==self.cfg.coreID and c==self.cfg.protocol) then
                self:event(event,a,b,c);self:draw()
            end
        end
    end)
    self:leaveGraphics()
    if not ok then error(issue,0) end
end
if ...=="__amaryllis_remote_test"then return App end
App.new(assert(readJSON("/amaryllis-remote.json"),"Remote configuration missing")):run()
