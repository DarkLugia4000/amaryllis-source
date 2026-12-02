-- Section: Boot entry | Load the installed console and role application environment.
local programEnv = _ENV
if type(programEnv) ~= "table" and type(getfenv) == "function" then
    local envOK, currentEnv = pcall(getfenv, 1)
    if envOK then programEnv = currentEnv end
end
local loaded, Console
local loadOK, chunk, loadIssue = pcall(loadfile, "/avionics/common/console.lua", nil, programEnv)
if loadOK and type(chunk) == "function" then
    loaded, Console = pcall(chunk)
else
    loaded, Console = false, loadOK and loadIssue or chunk
end
if not loaded or type(Console) ~= "table" or type(Console.start) ~= "function" then
    printError("Amaryllis common console could not start: " .. tostring(Console))
    return
end
local arguments = { ... }
-- First start after the fleet's assignments are imported: install every
-- computer's package before the console and flight software start. The
-- first-boot module restarts core when it finishes; it returns here only when it
-- cannot run, after which its marker is removed and normal boot continues.
if arguments[1] == nil and fs.exists("/installer/first-boot.json") then
    local firstLoaded, FirstBoot = pcall(function()
        return assert(loadfile("/installer/first_boot.lua", nil, programEnv))()
    end)
    if firstLoaded and type(FirstBoot) == "table" and FirstBoot.pending(fs) then
        local ran, issue = pcall(FirstBoot.run)
        if not ran then
            printError("First boot installation stopped: " .. tostring(issue))
            printError("Continuing with normal boot; packages install in the background.")
            pcall(FirstBoot.finish, fs)
            sleep(3)
        end
    elseif not firstLoaded then
        printError("First boot installation could not load: " .. tostring(FirstBoot))
        pcall(fs.delete, "/installer/first-boot.json")
    end
end
Console.start(arguments)
