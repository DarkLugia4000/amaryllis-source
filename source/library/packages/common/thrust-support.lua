-- Section: Shared thrust endpoint | Target interlocks, replay history and restart lifecycle.
local Support = {}
-- Summary: Bind common endpoint operations to one role's public controller and hardware adapter.
-- Installs pure target/interlock methods and the restart handler on Thrust. Helper closures
-- use only the supplied role and hardware; controller state is always passed explicitly.
function Support.new(Thrust, Hardware, runtime)
    -- The controller can run inside a chamber-link environment. Capture that
    -- environment explicitly: require() loads this module in its owning bundle,
    -- whose globals do not inherit the child's rednet/clock proxy.
    runtime = runtime or {}
    local os = runtime.os or os
    local rednet = runtime.rednet or rednet
    local peripheral = runtime.peripheral or peripheral
    local MAX_RETIRED_CORE_SESSIONS = 32
    local SYSTEM_RESTART_MAX_AGE = 15
    -- Check whether the supplied scalar is a finite Lua number; returns a boolean.
    local function finite(v)
        return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
    end
    -- Check a finite whole number against the caller's bounds; returns a boolean.
    local function integer(v, lo, hi)
        return finite(v) and v % 1 == 0 and v >= lo and v <= hi
    end
    -- Validate nonempty wire text against its byte limit and control-character rule.
    local function boundedText(v, max)
        return type(v) == "string" and #v > 0 and #v <= max and not v:find("[%c]")
    end
    -- Build an unambiguous replay-history key from the core ID and session length.
    local function coreSessionKey(coreId, session)
        return tostring(coreId) .. ":" .. tostring(#session) .. ":" .. session
    end
    -- Retain the last 32 core sessions, matching the display consumers, so a
    -- delayed session packet cannot restore old command authority without growing forever.
    -- Section: Endpoint context | Configuration, discovery and command identity.
    -- Summary: Record an obsolete core session in the bounded replay-rejection history.
    local function retireCoreSession(state, coreId, session)
        if not integer(coreId, 0, 65535) or not boundedText(session, 128) then return end
        state.retiredCoreSessions = state.retiredCoreSessions or {}
        state.retiredCoreSessionOrder = state.retiredCoreSessionOrder or {}
        local key = coreSessionKey(coreId, session)
        if state.retiredCoreSessions[key] then return end
        state.retiredCoreSessions[key] = true
        local order = state.retiredCoreSessionOrder
        order[#order + 1] = key
        if #order > MAX_RETIRED_CORE_SESSIONS then
            state.retiredCoreSessions[table.remove(order, 1)] = nil
        end
    end
    -- Validate a bounded restart identifier against the protocol character allowlist.
    local function safeSystemRestartId(value)
        return type(value) == "string" and #value > 0 and #value <= 128 and
            value:match("^[A-Za-z0-9._:%-]+$") ~= nil
    end
    -- Replace control characters and truncate a diagnostic to its wire byte limit.
    local function wireText(value, max)
        return tostring(value or ""):gsub("[%c]", " "):sub(1, max or 160)
    end
    -- Return the supplied number clipped to its lower and upper bounds.
    local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
    -- Copy a flat target/readback map into a fresh table; leaves the source unchanged.
    local function copyMap(source)
        local result = {}
        for key, value in pairs(source or {}) do result[key] = value end
        return result
    end
    -- Classify a registered thrust role as a controller or read-only sensor.
    local function roleKind(role)
        if Thrust.ROLE_DRIVES[role] then return "controller" end
        for _, name in ipairs(Thrust.SENSORS) do if name == role then return "sensor" end end
    end
    -- Return whether the requested channel appears in the supplied allowlist.
    local function inList(list, wanted)
        for _, value in ipairs(list or {}) do if value == wanted then return true end end
        return false
    end
    -- Create a fresh zero-demand map for the supplied drive names.
    local function zeroMap(drives)
        local result = {}
        for _, drive in ipairs(drives or {}) do result[drive] = 0 end
        return result
    end
    -- Return the opposing lateral channel name for a port/starboard drive.
    local function counterpart(drive)
        if type(drive) ~= "string" then return nil end
        if drive:match("%-p$") then return drive:sub(1, -2) .. "s" end
        if drive:match("%-s$") then return drive:sub(1, -2) .. "p" end
    end

    -- Targets are normalized transmission requests. Lateral pair exclusivity
    -- is checked before a command is accepted.
    -- Summary: Validate the requested drive target map against configured channels and limits.
    function Thrust.validateTargets(role, drives, targets)
        if type(targets) ~= "table" then return nil, "TARGETS MUST BE A MAP" end
        local checked = zeroMap(drives)
        for drive, value in pairs(targets) do
            if not inList(drives, drive) or not finite(value) then return nil, "UNKNOWN OR NONFINITE DRIVE TARGET" end
            if drive:match("^primary%-") then
                if value < -1 or value > 1 then return nil, "PRIMARY TARGET OUT OF RANGE" end
            elseif drive:match("^lateral%-") then
                if value < 0 or value > 1 then return nil, "LATERAL TARGET OUT OF RANGE" end
            else
                return nil, "UNKNOWN DRIVE KIND"
            end
            checked[drive] = value
        end
        for _, drive in ipairs(drives) do
            local other = counterpart(drive)
            if other and checked[drive] > 0 and checked[other] and checked[other] > 0 then
                return nil, "OPPOSING LATERALS REQUESTED TOGETHER"
            end
        end
        return checked
    end

    function Thrust.ramp(current, target, ratePerSecond, dt)
        if not finite(current) or not finite(target) or not finite(ratePerSecond) or not finite(dt) or
            ratePerSecond <= 0 or dt < 0 then return nil end
        local step = ratePerSecond * math.min(dt, 1)
        if current < target then return math.min(target, current + step) end
        return math.max(target, current - step)
    end

    -- Direction changes keep the live ramp, then require transmission zero, a
    -- continuous zero dwell, fresh bearing permission, and verified link feedback.
    -- Summary: Direction changes keep the live ramp, then require transmission zero, a continuous zero dwell, fresh bearing permission, and verified link feedback.
    function Thrust.directionStep(state, requested, shiftLevel, now, dwellSeconds, primaryDirectionReady, maxLevel)
        if type(state)~="table" or not finite(requested) or not finite(shiftLevel) or shiftLevel<0 or
            not finite(now) or not finite(dwellSeconds) or dwellSeconds<0 then
            return {target=0,phase="DIRECTION_STATE_INVALID"}
        end
        if state.direction~=1 and state.direction~=-1 then return {target=0,phase="DIRECTION_UNKNOWN"} end
        -- Direction follows executable transmission demand. A fractional request
        -- rounded to zero must not run the gearshift while producing no thrust.
        maxLevel=maxLevel or 256
        if not integer(maxLevel,1,256) then return {target=0,phase="DIRECTION_STATE_INVALID"} end
        if math.floor(math.abs(requested)*maxLevel+0.5)==0 then requested=0 end
        local sign=requested<0 and -1 or requested>0 and 1 or nil
        if not sign or sign==state.direction then
            state.zeroSince=nil
            return {target=math.abs(requested),phase="READY"}
        end
        if shiftLevel~=0 then
            state.zeroSince=nil
            return {target=0,phase="RAMPING_TO_ZERO"}
        end
        if not finite(state.zeroSince) then
            state.zeroSince=now
            return {target=0,phase="ZERO_DWELL"}
        end
        if now-state.zeroSince<dwellSeconds then return {target=0,phase="ZERO_DWELL"} end
        if primaryDirectionReady~=true then return {target=0,phase="WAITING_FOR_BEARING_ZERO"} end
        return {target=0,phase="SWITCHING_LINK",switchSignal=sign<0 and 15 or 0,direction=sign}
    end
    -- Gear selection may span an authenticated renewal of the same direction.
    -- Unlike a magnitude write, it is pinned to current intent and zero feedback,
    -- rather than the sequence token of one short-lived renewal packet.
    -- Summary: Gear selection may span an authenticated renewal of the same direction. Unlike a magnitude write, it is pinned to current intent and zero feedback, rather than the sequence token of one short-lived renewal packet.
    function Thrust.directionAuthority(state,intent,now)
        local target=state.desiredTargets and state.desiredTargets[intent.drive]
        local rb=state.readbacks and state.readbacks[intent.drive]
        local at=state.readbackSampleAt
        return not state.stopping and not state.pendingSystemRestart and state.hasCommand==true and
            state.session==intent.session and state.coreId==intent.coreId and state.nodeBoot==intent.nodeBoot and
            state.primaryBridgeBinding==intent.binding and state.configFingerprint==intent.fingerprint and
            finite(state.leaseUntil) and finite(now) and now<=state.leaseUntil and
            state.primaryDirectionReady==true and finite(target) and target*intent.direction>0 and
            math.floor(math.abs(target)*intent.maxLevel+0.5)>0 and rb and rb.valid==true and rb.shiftLevel==0 and
            finite(at) and now>=at and now-at<=(state.config.readbackStaleSeconds or 1)
    end
    -- On a side switch, the requested side stays at zero until the opposing
    -- transmission is read back at zero. Unknown readback never releases the gate.
    -- Summary: Apply the configured direction/neutral interlocks to requested drive targets.
    function Thrust.interlockTargets(drives, targets, readbacks)
        local gated, waiting = copyMap(targets), {}
        for _, drive in ipairs(drives or {}) do
            local other = counterpart(drive)
            if other and gated[drive] and gated[drive] > 0 then
                local state = readbacks and readbacks[other]
                if not state or state.mode == nil or state.level ~= 0 then
                    gated[drive] = 0
                    waiting[#waiting + 1] = drive
                end
            end
        end
        return gated, waiting
    end

    -- Summary: Construct the endpoint's boot, session, target and readback state.
    -- Compare a physical shift readback with the expected level for the bounded demand.
    local function settingMatches(definition, demand, shift)
        local maximum = definition and definition.maxLevel
        if not integer(maximum, 1, 256) then return demand == 0 and shift == 0 end
        local expected = Hardware.expectedShift(math.abs(demand), 0, maximum)
        return expected ~= nil and shift == expected
    end

    -- Section: Readbacks | Timestamped physical observations and status.
    -- Summary: Read and cache the configured endpoint drive levels.
    function Thrust.updateReadbacks(state, readbacks, now)
        state.rawShifts = copyMap(readbacks)
        state.readbacks, state.applied = {}, {}
        for _, drive in ipairs(state.drives) do
            local raw = readbacks[drive]
            local def = state.config.drives and state.config.drives[drive] or {}
            if raw and raw.mode == "incremental" and integer(raw.level, 0, 256) then
                state.readbacks[drive] = { shiftLevel = raw.level, valid = true }
                local maxLevel = def.maxLevel
                if integer(maxLevel, 1, 256) then
                    local applied=clamp(raw.level/maxLevel,0,1)
                    if drive:match("^primary%-") then
                        if state.direction then state.applied[drive]=applied*state.direction end
                    else state.applied[drive]=applied end
                end
            else
                state.readbacks[drive] = { valid = false }
            end
        end
        local targets = Thrust.targetsAt(state, now)
        local pending = state.pendingAppliedSeq
        if pending then
            local allSettled = true
            for _, drive in ipairs(state.drives) do
                local raw = readbacks[drive]
                local definition = state.config.drives and state.config.drives[drive] or {}
                if not raw or raw.mode ~= "incremental" or not integer(raw.level, 0, 256) or
                    not settingMatches(definition, targets[drive] or 0, raw.level) then
                    allSettled = false
                    break
                end
            end
            if allSettled then
                state.lastAppliedSeq = pending
                local active = false
                for _, value in pairs(targets) do if math.abs(value) > 0 then active = true end end
                state.phase = active and "APPLIED" or "ZERO READBACK CONFIRMED"
            end
        end
    end

    function Thrust.shouldWrite(state)
        return state.endpointKind == "controller" and state.writerEnabled == true and
            state.hasCommand == true and state.pendingSystemRestart == nil and state.systemRestarted ~= true
    end

    -- Age is for the last completed readback pass across every bound drive. A
    -- status heartbeat cannot make cached hardware observations look fresh.
    -- Summary: Build the bounded endpoint drive-readback view.
    function Thrust.readbackSnapshot(state, now, staleAfter)
        local age = finite(state.readbackSampleAt) and finite(now) and now >= state.readbackSampleAt and
            (now - state.readbackSampleAt) or nil
        local fresh = age ~= nil and finite(staleAfter) and staleAfter > 0 and age <= staleAfter
        local readbacks, applied = {}, {}
        if not fresh then
            -- Invalidate cached observations locally as well as on the wire. A
            -- later completed getter pass repopulates these maps.
            state.readbacks, state.applied = {}, {}
            for _, drive in ipairs(state.drives or {}) do state.readbacks[drive] = { valid = false } end
        end
        for _, drive in ipairs(state.drives or {}) do
            local readback = state.readbacks and state.readbacks[drive]
            if fresh and readback and readback.valid == true then
                readbacks[drive] = { shiftLevel = readback.shiftLevel, valid = true }
                if state.applied and finite(state.applied[drive]) then applied[drive] = state.applied[drive] end
            else
                readbacks[drive] = { valid = false }
            end
        end
        return age, fresh == true, readbacks, applied
    end

    -- Section: Endpoint context | Configuration, discovery and command identity.
    -- Summary: Evaluate the new-session neutral handover before accepting drive demand.
    local function neutralSessionWait(state)
        if state.endpointKind ~= "controller" or
            (state.reason ~= "NEW CORE SESSION" and state.stopRequested~=true) or state.leaseUntil ~= nil then
            return false
        end
        for _, drive in ipairs(state.drives or {}) do
            local target = state.desiredTargets and state.desiredTargets[drive]
            if target ~= 0 then return false end
        end
        return true
    end

    -- Section: Readbacks | Timestamped physical observations and status.
    -- Summary: Resolve the current endpoint configuration, binding or authority issue.
    local function controllerStatusReason(state, fresh, allValid)
        local reason = state.reason
        if neutralSessionWait(state) then
            reason = nil
            if state.configValid ~= true then reason = state.configReason or "CONFIG INVALID"
            elseif state.bindingReady ~= true then reason = state.bindingReason or "BINDINGS NOT READY"
            elseif state.config.commissionZeroOnStartup == true and state.commissioningStatus ~= "READY" then
                reason = state.commissioningReason or "STARTUP ZERO/INCREMENTAL COMMISSIONING NOT COMPLETE"
            elseif state.writerEnabled ~= true then
                reason = state.config.enabled == true and "WRITER NOT READY" or "WRITER DISABLED IN CONFIG"
            elseif state.ready ~= true then reason = "NETWORK UNAVAILABLE"
            end
        end
        if not fresh then reason = reason or "TRANSMISSION READBACK STALE"
        elseif not allValid then reason = reason or "TRANSMISSION MODE OR READBACK INVALID" end
        return reason
    end

    local PACKAGE_BY_ROLE = {
        ["thrust-lb"]={role="chamber_fl",packageId="amaryllis.chamber.fl"},
        ["thrust-rb"]={role="chamber_fr",packageId="amaryllis.chamber.fr"},
        ["thrust-ls"]={role="chamber_bl",packageId="amaryllis.chamber.bl"},
        ["thrust-rs"]={role="chamber_br",packageId="amaryllis.chamber.br"},
        ["primary-left"]={role="primary_l",packageId="amaryllis.primary.l"},
        ["primary-right"]={role="primary_r",packageId="amaryllis.primary.r"},
    }
    -- Section: Endpoint context | Configuration, discovery and command identity.
    -- Summary: Validate the installed core, role and local computer identity.
    local function validInstalledIdentity(config, role)
        local expected=config.coordinatorRole and {role=role,packageId="amaryllis.thrust."..role:sub(8)} or PACKAGE_BY_ROLE[role]
        local install=config and config.install
        local id=type(os.getComputerID)=="function" and os.getComputerID() or nil
        if not expected or type(install)~="table" or install.protocol~="amaryllis.install.v1" or
            install.role~=expected.role or config.role~=expected.role or install.packageId~=expected.packageId or
            not integer(install.version,2,2147483647) or install.label~=config.label or config.protocol~="amaryllis.v1" or
            not integer(install.installer_core_id,0,65535) or config.app_core_id~=install.installer_core_id or
            not boundedText(install.coreSession,128) or
            install.installer_computer_id~=id or config.computerId~=id then
            return false,"INSTALLED ROLE OR COMPUTER IDENTITY MISMATCH"
        end
        return true
    end
    -- Summary: Validate the role's required configuration fields and operating bounds.
    local function validateConfig(config, role, endpointKind)
        local configRole = type(config) == "table" and (config.thrustRole or config.telemetryRole or config.role) or nil
        local roleMatches = type(config) == "table" and (configRole == role or
            (config.role == "auto" and endpointKind == "sensor" and roleKind(role) == "sensor"))
        if type(config) ~= "table" or config.version ~= 1 or config.protocol ~= "amaryllis.v1" or not roleMatches or
            config.endpointKind ~= endpointKind then return false, "ROLE OR CONFIG VERSION MISMATCH" end
        if endpointKind == "sensor" then return true end
        if type(config.enabled) ~= "boolean" or type(config.bindingsVerified) ~= "boolean" or
            type(config.drives) ~= "table" or type(config.bindings) ~= "table" then
            return false, "CONTROLLER CONFIGURATION IS INCOMPLETE"
        end
        local rear = role == "thrust-ls" or role == "thrust-rs"
        if rear then
            local expectedPrimary = role == "thrust-ls" and "primary-left" or "primary-right"
            local function validFrequencyItem(value)
                return type(value)=="string" and #value<=128 and
                    value:match("^[a-z0-9_.%-]+:[a-z0-9_./%-]+$")~=nil
            end
            local direction = config.primaryDirection
            local gasSide = type(config.networks) == "table" and config.networks.gas or nil
            local discoverySide = config.coordinatorRole and "back" or (type(config.providerDiscovery) == "table" and config.providerDiscovery.networkSide or nil)
            local validGasSide = type(gasSide) == "string" and gasSide:match("^[a-z]+$") ~= nil
            if type(direction) ~= "table" or direction.speedZeroRequired ~= true
                or direction.forwardSignal ~= 0 or direction.reverseSignal ~= 15
                or direction.zeroDwellSeconds ~= 1.0 or type(direction.link) ~= "table"
                or not validGasSide or discoverySide ~= gasSide or direction.link.side ~= gasSide
                or not validFrequencyItem(direction.link.itemID1)
                or not validFrequencyItem(direction.link.itemID2) then
                return false, "PRIMARY DIRECTION LINK CONFIGURATION INVALID"
            end
            if not config.bindings[expectedPrimary] or (config.coordinatorRole and config.bindings[expectedPrimary].networkSide~="back") or (not config.coordinatorRole and config.bindings[expectedPrimary].peripheral~="top") then
                return false, "PRIMARY TRANSMISSION MUST USE TOP DISCOVERY"
            end
        elseif config.primaryDirection ~= nil then
            return false, "DIRECTION LINK IS ONLY VALID FOR A REAR PRIMARY"
        end
        if config.commissionZeroOnStartup ~= nil and type(config.commissionZeroOnStartup) ~= "boolean" then
            return false, "commissionZeroOnStartup MUST BE A BOOLEAN"
        end
        if config.commissionZeroOnStartup == true and
            (config.enabled ~= true or config.bindingsVerified ~= true or type(config.bindingFingerprint) ~= "string" or
                config.bindingFingerprint == "") then
            return false, "STARTUP COMMISSIONING REQUIRES AN ENABLED, VERIFIED BINDING"
        end
        local expected = Thrust.ROLE_DRIVES[role] or {}
        for key in pairs(config.drives) do if not inList(expected, key) then return false, "UNEXPECTED DRIVE: " .. tostring(key) end end
        for key in pairs(config.bindings) do if not inList(expected, key) then return false, "UNEXPECTED BINDING: " .. tostring(key) end end
        for _, drive in ipairs(expected) do
            local definition = config.drives[drive]
            local binding = config.bindings[drive]
            if type(definition) ~= "table" or type(binding) ~= "table" then return false, "DRIVE CONFIG MISSING: " .. drive end
            if not integer(definition.maxLevel, 0, 256) or (config.enabled and definition.maxLevel == 0) then
                return false, "INVALID VERIFIED LIMIT FOR " .. drive
            end
            if not finite(definition.rampPerSecond) or definition.rampPerSecond <= 0 or definition.rampPerSecond > 1 then
                return false, "INVALID RAMP LIMIT FOR " .. drive
            end
            if definition.commissionModeOnCommand ~= nil then
                return false, "MODE COMMISSIONING IS MANUAL; REMOVE commissionModeOnCommand"
            end
            -- On Amaryllis each thrust computer's right network reaches the
            -- port thruster (-p) and its left network reaches the starboard
            -- thruster (-s), as observed in flight.
            local expectedSide = drive:match("%-p$") and "right" or drive:match("%-s$") and "left"
            if expectedSide and binding.networkSide ~= expectedSide then return false, "LATERAL NETWORK SIDE INVALID FOR " .. drive end
            if drive:match("^primary%-") and ((config.coordinatorRole and binding.networkSide~="back") or
                (not config.coordinatorRole and binding.peripheral~="top")) then return false, "PRIMARY TRANSMISSION ROUTE INVALID FOR " .. drive end
            if (type(binding.peripheral) ~= "string" or binding.peripheral == "") and (type(binding.networkSide) ~= "string" or binding.networkSide == "") then return false, "PERIPHERAL ROUTE MISSING FOR " .. drive end
        end
        local ttl = config.maxCommandTtlSeconds
        if not finite(ttl) or ttl <= 0 or ttl > 3 then return false, "INVALID MAXIMUM COMMAND TTL" end
        local readbackStale = config.readbackStaleSeconds
        if not finite(readbackStale) or readbackStale <= 0 or readbackStale > 3 then
            return false, "INVALID READBACK FRESHNESS LIMIT"
        end
        return true
    end
    Thrust.validateConfig = validateConfig

    -- Summary: Discover and open role-network modems through rednet.
    local function connectRednet()
        local opened = {}
        if type(peripheral) ~= "table" or type(peripheral.getNames) ~= "function" or type(rednet) ~= "table" then
            return opened, "REDNET OR PERIPHERAL API UNAVAILABLE"
        end
        local ok, names = pcall(peripheral.getNames)
        if not ok or type(names) ~= "table" then return opened, "COULD NOT ENUMERATE MODEMS" end
        table.sort(names)
        for _, name in ipairs(names) do
            local isModem = false
            if type(peripheral.hasType) == "function" then
                local good, yes = pcall(peripheral.hasType, name, "modem")
                isModem = good and yes == true
            end
            if not isModem and type(peripheral.getType) == "function" then
                local good, kind = pcall(peripheral.getType, name)
                isModem = good and (kind == "modem" or (type(kind) == "table" and inList(kind, "modem")))
            end
            if isModem then
                local good = pcall(rednet.open, name)
                if good then opened[#opened + 1] = name end
            end
        end
        if #opened == 0 then return opened, "NO MODEM PERIPHERAL FOUND" end
        return opened
    end

    -- Broadcast a role packet using the thrust protocol; returns send success.
    local function sendBroadcast(packet)
        if not rednet or type(rednet.broadcast) ~= "function" then return false end
        local ok, result = pcall(rednet.broadcast, packet, Thrust.PROTOCOL)
        return ok and result ~= false
    end
    -- Send a role packet to the selected computer using the thrust protocol.
    local function sendDirect(id, packet)
        if not rednet or type(rednet.send) ~= "function" then return false end
        local ok, result = pcall(rednet.send, id, packet, Thrust.PROTOCOL)
        return ok and result ~= false
    end

    -- Load the local role configuration through the shared hardware configuration loader.
    local function readConfig()
        return require("hardware").lift.loadConfig("/avionics/config.json")
    end

    -- Summary: Create this boot's node token from the current clock and a per-computer random value.
    local function bootToken()
        local epoch = type(os.epoch) == "function" and os.epoch("utc") or math.floor(os.clock() * 1000)
        -- Do not call math.randomseed here. rednet draws its message IDs from the same generator and
        -- silently drops IDs it has recently seen, so two computers that boot a few milliseconds
        -- apart with seed epoch+id would send identical IDs and one would be dropped. ComputerCraft
        -- already seeds the generator independently on each computer.
        return tostring(epoch or 0) .. "-" .. tostring(math.random(100000, 999999))
    end

    -- Summary: Rediscover role hardware and update its binding identity and availability.
    local function refreshBindings(state, config, role)
        local found, reason = Hardware.discover()
        if not found then return {}, false, reason, nil end
        local bindings, reasons = Hardware.controllerBindings(config, found)
        if config.primaryDirection then
            local bridge, bridgeReason=Hardware.primaryDirectionBinding(config,found)
            state.primaryBridgeBinding=bridge
            if not bridge then
                reasons[#reasons+1]=bridgeReason
                state.directionVerified=false;state.directionPhase="DIRECTION_LINK_FAULT"
            else
                local signal,signalReason=Hardware.readDirectionSignal(bridge)
                if signal==nil then
                    reasons[#reasons+1]=signalReason
                    state.directionVerified=false;state.directionPhase="DIRECTION_LINK_FAULT"
                else
                    state.directionSignal=signal;state.direction=signal==0 and 1 or -1
                    state.directionVerified=true
                    if state.directionPhase=="DISCOVERING" or state.directionPhase=="DIRECTION_LINK_FAULT" then state.directionPhase="READY" end
                end
            end
        end
        local currentFingerprint=Hardware.inventoryFingerprint(role,config.bindings)
        if config.bindingsVerified~=true then reasons[#reasons+1]="BINDINGS_NOT_COMMISSIONED" end
        if type(config.bindingFingerprint)~="string" or config.bindingFingerprint~=currentFingerprint then reasons[#reasons+1]="BINDING_FINGERPRINT_MISMATCH" end
        local ready=#reasons==0
        return bindings,ready,table.concat(reasons,"; "),found
    end
    -- Section: Readbacks | Timestamped physical observations and status.
    -- Summary: Refresh the endpoint's configuration, hardware and drive readback status.
    local function refreshStatus(state, config, configValid, bindingReady, bindingReason, networkReady)
        state.configValid = configValid == true
        state.bindingReady = bindingReady == true
        local commissioningReady = config.commissionZeroOnStartup ~= true or state.commissioningStatus == "READY"
        state.writerEnabled = state.endpointKind == "controller" and state.configValid and
            state.bindingReady and config.enabled == true and commissioningReady
        state.enabled = state.endpointKind == "sensor" or config.enabled == true
        state.ready = state.endpointKind == "sensor" and networkReady == true or state.writerEnabled and networkReady == true
        if not state.configValid then state.reason = state.configReason or "CONFIG INVALID"
        elseif state.endpointKind == "controller" and not state.bindingReady then state.reason = bindingReason or "BINDINGS NOT READY"
        elseif state.endpointKind == "controller" and config.commissionZeroOnStartup == true and not commissioningReady then
            state.reason = state.commissioningReason or "STARTUP ZERO/INCREMENTAL COMMISSIONING NOT COMPLETE"
        elseif state.endpointKind == "controller" and not state.writerEnabled then state.reason = "WRITER DISABLED IN CONFIG"
        elseif not networkReady then state.reason = "NETWORK UNAVAILABLE"
        elseif state.reason == "CONFIG INVALID" or state.reason == "BINDINGS NOT READY" or state.reason == "WRITER DISABLED IN CONFIG" or
            state.reason == "NETWORK UNAVAILABLE" or state.reason == "STARTUP ZERO/INCREMENTAL COMMISSIONING NOT COMPLETE" then state.reason = nil end
    end

    -- Section: Endpoint context | Configuration, discovery and command identity.
    -- Summary: Advance endpoint control authority and the current requested drive operation.
    -- Check restart identity, writer ownership and the 15-second freshness window.
    local function restartStillAuthorized(state, command, now)
        return state.pendingSystemRestart == command and
            state.coreId == command.coreId and state.coreId == command.sender and
            state.session == command.session and state.role == command.role and
            state.nodeBoot == command.nodeBoot and state.writerToken == command.writerToken and
            finite(state.lastSessionAt) and now >= state.lastSessionAt and
            now - state.lastSessionAt <= SYSTEM_RESTART_MAX_AGE and
            now >= command.receivedAt and now - command.receivedAt <= SYSTEM_RESTART_MAX_AGE
    end

    -- Section: Output operations | Verified targets applied under current authority.
    -- Summary: Write verified zero demand to each configured propulsion drive.
    local function forceZeroConfiguredDrives(state, bindings, stillAuthorized, wait)
        if state.endpointKind == "sensor" then return true, "READ_ONLY_SENSOR" end
        bindings = bindings or {}
        wait = wait or function(seconds) sleep(seconds) end
        local verifiedAll, faults = true, {}
        if #state.drives == 0 then return false, "NO_CONFIGURED_TRANSMISSIONS" end
        for _, drive in ipairs(state.drives) do
            if not stillAuthorized() then return nil, "RESTART_AUTHORITY_EXPIRED_DURING_ZERO" end
            local binding = bindings[drive]
            if not binding or not binding.object then
                verifiedAll = false
                faults[#faults + 1] = "UNBOUND:" .. tostring(drive)
            else
                local wrote, writeReason = Hardware.writeSafeZero(binding, stillAuthorized)
                if not stillAuthorized() then return nil, "RESTART_AUTHORITY_EXPIRED_DURING_ZERO" end
                local driveVerified, lastReason = false, writeReason
                for attempt = 1, 10 do
                    if not stillAuthorized() then return nil, "RESTART_AUTHORITY_EXPIRED_DURING_ZERO" end
                    local level, readReason = Hardware.readShift(binding, stillAuthorized)
                    if level == 0 then driveVerified = true; break end
                    lastReason = readReason or ("ZERO_READBACK:" .. tostring(level))
                    if attempt < 10 then
                        local waited, waitReason = pcall(wait, 0.1)
                        if not waited then lastReason = "ZERO_SETTLE_WAIT_FAILED:" .. tostring(waitReason); break end
                    end
                end
                if not driveVerified then
                    verifiedAll = false
                    faults[#faults + 1] = tostring(drive) .. ":" .. tostring(lastReason or "ZERO_NOT_VERIFIED")
                elseif not wrote and writeReason then
                    -- A verified zero is authoritative even if a setter reported
                    -- a late error, but retain that hardware detail in the ACK.
                    faults[#faults + 1] = tostring(drive) .. ":" .. tostring(writeReason)
                end
            end
        end
        local detail = verifiedAll and "ALL_CONFIGURED_TRANSMISSIONS_ZERO_VERIFIED" or table.concat(faults, "; ")
        return verifiedAll, wireText(detail, 160)
    end

    -- Summary: Send the correlated restart acceptance or rejection to core.
    local function sendSystemRestartAck(state, reply, rednetApi)
        if state.coreId ~= reply.sender or state.session ~= reply.session or
            state.nodeBoot ~= reply.currentNodeBoot then return false end
        local network = rednetApi or rednet
        if not network or type(network.send) ~= "function" then return false end
        local packet = {
            v = 1, kind = "system_restart_ack", session = reply.session,
            requestId = reply.requestId, targetLabel = reply.targetLabel,
            nodeBoot = reply.nodeBoot, bootToken = reply.bootToken,
            accepted = reply.accepted == true, zeroVerified = reply.zeroVerified == true,
            detail = wireText(reply.detail, 160),
        }
        local ok, sent = pcall(network.send, reply.sender, packet, Thrust.PROTOCOL)
        return ok and sent == true
    end

    -- Section: Endpoint context | Configuration, discovery and command identity.
    -- Summary: Acknowledge and execute a fresh authorized reboot after writer completion.
    local function processPendingSystemRestart(state, bindings, now, rednetApi, wait, reboot)
        now = now or os.clock()
        local errorReply = state.pendingSystemRestartAck
        if errorReply then
            if not sendSystemRestartAck(state, errorReply, rednetApi) then
                state.systemRestartRetryAt = now + 0.5
                return false
            end
            if state.pendingSystemRestartAck == errorReply then state.pendingSystemRestartAck = nil end
            state.systemRestartRetryAt = nil
            return true
        end

        local command = state.pendingSystemRestart
        if not command or (state.systemRestartRetryAt and now < state.systemRestartRetryAt) then return false end
        if not restartStillAuthorized(state, command, now) then
            if state.coreId == command.coreId and state.session == command.session and
                state.nodeBoot == command.nodeBoot then
                state.pendingSystemRestartAck = {
                    sender = command.sender, session = command.session,
                    requestId = command.requestId, targetLabel = command.targetLabel,
                    nodeBoot = command.nodeBoot, currentNodeBoot = state.nodeBoot,
                    bootToken = command.bootToken, accepted = false, zeroVerified = false,
                    detail = "RESTART_REQUEST_EXPIRED_OR_SUPERSEDED",
                }
                state.pendingSystemRestart = nil
                return processPendingSystemRestart(state, bindings, now, rednetApi, wait, reboot)
            end
            state.pendingSystemRestart = nil
            return false
        end

        local stillAuthorized = function() return restartStillAuthorized(state, command, os.clock()) end
        local zeroVerified, detail = forceZeroConfiguredDrives(state, bindings or state.bindings, stillAuthorized, wait)
        if zeroVerified == nil then
            if state.pendingSystemRestart == command then
                state.pendingSystemRestartAck = {
                    sender = command.sender, session = command.session,
                    requestId = command.requestId, targetLabel = command.targetLabel,
                    nodeBoot = command.nodeBoot, currentNodeBoot = state.nodeBoot,
                    bootToken = command.bootToken, accepted = false, zeroVerified = false,
                    detail = detail,
                }
                state.pendingSystemRestart = nil
                return processPendingSystemRestart(state, bindings, os.clock(), rednetApi, wait, reboot)
            end
            return false
        end
        if not stillAuthorized() then
            state.pendingSystemRestart = nil
            return false
        end

        local reply = {
            sender = command.sender, session = command.session,
            requestId = command.requestId, targetLabel = command.targetLabel,
            nodeBoot = command.nodeBoot, currentNodeBoot = state.nodeBoot,
            bootToken = command.bootToken, accepted = true,
            zeroVerified = zeroVerified, detail = detail,
        }
        if not sendSystemRestartAck(state, reply, rednetApi) then
            state.systemRestartRetryAt = os.clock() + 0.5
            state.lastApplyFault = "SYSTEM_RESTART_ACK_SEND_FAILED"
            return false
        end
        if not stillAuthorized() then
            if state.pendingSystemRestart == command then state.pendingSystemRestart = nil end
            state.reason = "SYSTEM RESTART AUTHORITY EXPIRED AFTER ACK"
            return false
        end
        state.pendingSystemRestart = nil
        state.systemRestartRetryAt = nil
        state.systemRestarted = true
        if zeroVerified then state.reason = nil else state.reason = detail end
        state.phase = zeroVerified and "SYSTEM RESTART ACCEPTED; ZERO VERIFIED" or "SYSTEM RESTART ACCEPTED; ZERO FAULT"
        local restart = reboot or os.reboot
        if type(restart) == "function" then restart() end
        return true
    end
    Thrust.processSystemRestart = processPendingSystemRestart

    return {
        finite = finite,
        integer = integer,
        boundedText = boundedText,
        coreSessionKey = coreSessionKey,
        retireCoreSession = retireCoreSession,
        safeSystemRestartId = safeSystemRestartId,
        wireText = wireText,
        clamp = clamp,
        copyMap = copyMap,
        roleKind = roleKind,
        zeroMap = zeroMap,
        settingMatches = settingMatches,
        neutralSessionWait = neutralSessionWait,
        controllerStatusReason = controllerStatusReason,
        validInstalledIdentity = validInstalledIdentity,
        validateConfig = validateConfig,
        connectRednet = connectRednet,
        sendBroadcast = sendBroadcast,
        sendDirect = sendDirect,
        readConfig = readConfig,
        bootToken = bootToken,
        refreshBindings = refreshBindings,
        refreshStatus = refreshStatus,
        processPendingSystemRestart = processPendingSystemRestart,
    }
end
return Support
