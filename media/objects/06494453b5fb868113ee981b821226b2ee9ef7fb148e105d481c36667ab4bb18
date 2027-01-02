-- Section: Installation pixels | Core's package installer screen on a 306 x 171 CC: Graphics canvas.
-- Web-only companion of /installer/progress.lua (install-screen.lua), installed
-- as /installer/progress_pixels.lua by web setup and core updates. Returns a
-- function taking (Progress, shared) that adds Progress:canvas (paint the
-- screen model) and Progress:flush (send it in graphics mode 1). shared holds
-- the text renderer's helpers: clean, stateTone and stateLabel.
return function(Progress,shared)
    local clean,stateTone,stateLabel=shared.clean,shared.stateTone,shared.stateLabel

    Progress.WIDTH,Progress.HEIGHT=306,171
    -- Mode-1 palette indices of the default ComputerCraft colours.
    local pixelColors={
        white=0,
        orange=1,
        yellow=4,
        lime=5,
        gray=7,
        lightGray=8,
        cyan=9,
        red=14,
        black=15,
    }
    -- The navigator's 5 x 7 font (pixels.lua), uppercase only. Each glyph is
    -- seven rows of five pixels; characters without a glyph draw as "?".
    local font={}
    local slashed={
        A="01110/10001/10001/11111/10001/10001/10001",
        B="11110/10001/10001/11110/10001/10001/11110",
        C="01111/10000/10000/10000/10000/10000/01111",
        D="11110/10001/10001/10001/10001/10001/11110",
        E="11111/10000/10000/11110/10000/10000/11111",
        F="11111/10000/10000/11110/10000/10000/10000",
        G="01111/10000/10000/10111/10001/10001/01111",
        H="10001/10001/10001/11111/10001/10001/10001",
        I="01110/00100/00100/00100/00100/00100/01110",
        J="00111/00010/00010/00010/10010/10010/01100",
        K="10001/10010/10100/11000/10100/10010/10001",
        L="10000/10000/10000/10000/10000/10000/11111",
        M="10001/11011/10101/10101/10001/10001/10001",
        N="10001/11001/11001/10101/10011/10011/10001",
        O="01110/10001/10001/10001/10001/10001/01110",
        P="11110/10001/10001/11110/10000/10000/10000",
        Q="01110/10001/10001/10001/10101/10010/01101",
        R="11110/10001/10001/11110/10100/10010/10001",
        S="01111/10000/10000/01110/00001/00001/11110",
        T="11111/00100/00100/00100/00100/00100/00100",
        U="10001/10001/10001/10001/10001/10001/01110",
        V="10001/10001/10001/10001/10001/01010/00100",
        W="10001/10001/10001/10101/10101/10101/01010",
        X="10001/10001/01010/00100/01010/10001/10001",
        Y="10001/10001/01010/00100/00100/00100/00100",
        Z="11111/00001/00010/00100/01000/10000/11111",
        ["0"]="01110/10001/10011/10101/11001/10001/01110",
        ["1"]="00100/01100/00100/00100/00100/00100/01110",
        ["2"]="01110/10001/00001/00010/00100/01000/11111",
        ["3"]="11110/00001/00001/01110/00001/00001/11110",
        ["4"]="00010/00110/01010/10010/11111/00010/00010",
        ["5"]="11111/10000/10000/11110/00001/00001/11110",
        ["6"]="01110/10000/10000/11110/10001/10001/01110",
        ["7"]="11111/00001/00010/00100/01000/01000/01000",
        ["8"]="01110/10001/10001/01110/10001/10001/01110",
        ["9"]="01110/10001/10001/01111/00001/00001/01110",
        [" "]="00000/00000/00000/00000/00000/00000/00000",
        ["."]="00000/00000/00000/00000/00000/00110/00110",
        ["-"]="00000/00000/00000/11111/00000/00000/00000",
        ["+"]="00000/00100/00100/11111/00100/00100/00000",
        ["/"]="00001/00010/00010/00100/01000/01000/10000",
        ["?"]="01110/10001/00001/00010/00100/00000/00100",
        [":"]="00000/00110/00110/00000/00110/00110/00000",
        ["("]="00010/00100/01000/01000/01000/00100/00010",
        [")"]="01000/00100/00010/00010/00010/00100/01000",
        [","]="00000/00000/00000/00000/00110/00100/01000",
        ["_"]="00000/00000/00000/00000/00000/00000/11111",
        [";"]="00000/00110/00110/00000/00110/00100/01000",
        ["%"]="11001/11010/00100/01000/10110/00110/00000",
    }
    for key,rows in pairs(slashed) do font[key]=rows:gsub("/","") end

    local Canvas={}
    Canvas.__index=Canvas
    -- Summary: Allocate a black canvas of palette-index rows (zero-based pixel coordinates).
    function Canvas.new(width,height)
        local rows={}
        for y=1,height do
            local row={}
            for x=1,width do row[x]=pixelColors.black end
            rows[y]=row
        end
        return setmetatable({width=width,height=height,rows=rows},Canvas)
    end
    -- Summary: Fill a clipped rectangle, or only its one-pixel outline, with a named colour.
    function Canvas:rect(x,y,w,h,color,outline)
        local index=pixelColors[color] or pixelColors.white
        for yy=math.max(0,y),math.min(self.height-1,y+h-1) do
            for xx=math.max(0,x),math.min(self.width-1,x+w-1) do
                if not outline or yy==y or yy==y+h-1 or xx==x or xx==x+w-1 then
                    self.rows[yy+1][xx+1]=index
                end
            end
        end
    end
    -- Summary: Draw uppercase text in the 5 x 7 font at a whole-number scale, cut to maxChars.
    -- Each character advances 6 * scale pixels. Returns the drawn width in pixels.
    function Canvas:text(x,y,value,color,scale,maxChars)
        scale=scale or 1
        -- The font has no "#"; pixel rows show computer IDs as plain numbers.
        local text=string.upper(clean(value)):gsub("#","")
        if maxChars and #text>maxChars then text=text:sub(1,math.max(0,maxChars)) end
        for i=1,#text do
            local glyph=font[text:sub(i,i)] or font["?"]
            for gy=0,6 do
                for gx=0,4 do
                    if glyph:sub(gy*5+gx+1,gy*5+gx+1)=="1" then
                        self:rect(x+(i-1)*6*scale+gx*scale,y+gy*scale,scale,scale,color)
                    end
                end
            end
        end
        return #text*6*scale
    end
    -- Summary: Draw text ending at pixel column right (exclusive of the last glyph gap).
    function Canvas:rightText(right,y,value,color,scale)
        scale=scale or 1
        local width=#(clean(value):gsub("#",""))*6*scale-scale
        self:text(right-width,y,value,color,scale)
    end

    -- Summary: Paint the screen model on a fresh canvas.
    -- Layout (pixels): title row 3, rule 13; installed count at scale 2 and
    -- elapsed time 18-34; one 6-pixel segment per computer at 38; detail lines at
    -- 52, 62, 72 (or the transfer bar at 73) and 83; rule 91; computer table from
    -- 96 in two columns of seven 9-pixel rows; rule 160; footer at 163. The skip
    -- prompt is a yellow-outlined box over the detail and table area.
    function Progress:canvas(status)
        local model=self:model(status)
        local c=Canvas.new(Progress.WIDTH,Progress.HEIGHT)
        local right=Progress.WIDTH-4
        -- Header: title, core ID and the installed count with elapsed time.
        c:text(4,3,self.repair and "Fleet repair" or self.firstBoot and "First boot installation" or "Package installer","cyan")
        if self.coreID then c:rightText(right,3,"Core "..self.coreID,"lightGray") end
        c:rect(0,13,Progress.WIDTH,1,"gray")
        if self.repair and model.total==0 then
            c:text(4,18,"Repair fleet","white",2)
        else
            local installedText=model.installed.."/"..model.total
            local countWidth=c:text(4,18,installedText,"white",2)
            c:text(4+countWidth+4,25,self.repair and "Repaired" or "Installed","lightGray")
        end
        c:rightText(right,18,"Elapsed","lightGray")
        c:rightText(right,27,model.elapsed,"white")
        -- One segment per computer in table order, filled by its state.
        local segments=math.max(1,#model.rows)
        local gap=2
        local segment=math.max(1,math.floor((Progress.WIDTH-8-gap*(segments-1))/segments))
        local x=4
        for _,entry in ipairs(model.rows) do
            c:rect(x,38,segment,6,"gray")
            if entry.state=="DONE" or entry.state=="FAULT" or entry.state=="NO REPLY" then
                c:rect(x,38,segment,6,stateTone(entry.state))
            elseif entry.state=="SEND" then
                c:rect(x,38,math.max(1,math.floor(segment*(entry.row.percent or 0)/100)),6,"yellow")
            elseif entry.state~="WAIT" and entry.state~="NO ID" then
                c:rect(x,38,math.max(1,math.floor(segment/4)),6,"yellow")
            end
            x=x+segment+gap
        end
        -- Detail lines; the third holds the transfer bar while bytes move.
        local detailY={52,62,72,83}
        for index=1,4 do
            local entry=model.detail[index]
            if index==3 and model.fraction then
                c:rect(4,73,Progress.WIDTH-8,7,"gray")
                c:rect(4,73,math.floor((Progress.WIDTH-8)*model.fraction),7,"cyan")
            elseif entry then
                local maxChars=math.floor((Progress.WIDTH-8)/6)
                if entry.right and entry.right~="" then maxChars=maxChars-#entry.right-1 end
                c:text(4,detailY[index],entry.text,entry.tone,1,maxChars)
                if entry.right and entry.right~="" then c:rightText(right,detailY[index],entry.right,entry.rightTone) end
            end
        end
        -- Computer table: state square, ID, role and state in two columns of seven.
        c:rect(0,91,Progress.WIDTH,1,"gray")
        for index,entry in ipairs(model.rows) do
            if index>14 then break end
            local column=math.floor((index-1)/7)
            local row=(index-1)%7
            local x0=4+column*153
            local y0=96+row*9
            local tone=stateTone(entry.state)
            c:rect(x0,y0+1,5,5,tone)
            if entry.row.id then c:rightText(x0+21,y0,tostring(entry.row.id),"lightGray") end
            c:text(x0+26,y0,entry.row.role,"white",1,13)
            c:rightText(x0+148,y0,stateLabel(entry),tone)
        end
        -- Footer: skip key on first boot, state reader note on the right.
        c:rect(0,160,Progress.WIDTH,1,"gray")
        if model.footer then c:text(4,163,model.footer.text,model.footer.tone) end
        c:rightText(right,163,model.stateLine.text,model.stateLine.tone)
        if model.prompt=="skip" then
            -- Skip confirmation: the unfinished computers and the two keys.
            local list=model.unfinished or {}
            local shownRows=math.min(#list,4)
            local height=74+shownRows*10
            -- The box starts below the segment row when it fits above the footer.
            local top=math.max(16,math.min(44,Progress.HEIGHT-6-height))
            c:rect(28,top,250,height,"black")
            c:rect(28,top,250,height,"yellow",true)
            c:text(36,top+8,"Skip to normal boot?","yellow")
            c:text(36,top+22,"Flight software starts now.","white")
            c:text(36,top+32,"These keep installing in the","white")
            c:text(36,top+42,"background:","white")
            for index=1,shownRows do
                local entry=list[index]
                local y0=top+54+(index-1)*10
                if index==4 and #list>4 then
                    c:text(46,y0,"+"..(#list-3).." more","lightGray")
                else
                    local tone=stateTone(entry.state)
                    c:rect(36,y0+1,5,5,tone)
                    c:text(46,y0,tostring(entry.row.id or "?").."  "..entry.row.role,"white",1,22)
                    c:rightText(270,y0,stateLabel(entry),tone)
                end
            end
            local keysY=top+height-14
            c:text(36,keysY,"Y skip and restart","lime")
            c:rightText(270,keysY,"N keep waiting","white")
        end
        return c,model
    end

    -- Summary: Send the canvas to the screen in graphics mode, scaled by whole steps and centred.
    -- Enters mode 1 and clears to black on first use or after a resize; afterwards
    -- only rows that changed are sent. Returns false with a reason when the screen
    -- is smaller than the canvas, which moves this view to the text renderer.
    function Progress:flush(canvas)
        local screen=self.screen
        local w,h=screen.getSize(1)
        if type(w)~="number" or type(h)~="number" or w<canvas.width or h<canvas.height then
            return false,"screen smaller than "..canvas.width.." x "..canvas.height.." pixels"
        end
        local scale=math.max(1,math.min(math.floor(w/canvas.width),math.floor(h/canvas.height)))
        local dw,dh=canvas.width*scale,canvas.height*scale
        local ox,oy=math.floor((w-dw)/2),math.floor((h-dh)/2)
        local resized=self.pixelW~=w or self.pixelH~=h
        if not self.graphicsActive or resized then
            screen.setGraphicsMode(1)
            if screen.setFrozen then screen.setFrozen(false) end
            screen.drawPixels(0,0,pixelColors.black,w,h)
            self.previous=nil
        end
        local rows={}
        for y=0,dh-1 do
            local source=canvas.rows[math.floor(y/scale)+1]
            local row={}
            for x=0,dw-1 do row[#row+1]=string.char(source[math.floor(x/scale)+1]) end
            rows[y+1]=table.concat(row)
        end
        for y,row in ipairs(rows) do
            if not self.previous or self.previous[y]~=row then screen.drawPixels(ox,oy+y-1,{row}) end
        end
        self.previous=rows
        self.pixelW,self.pixelH=w,h
        self.graphicsActive=true
        return true
    end

end
