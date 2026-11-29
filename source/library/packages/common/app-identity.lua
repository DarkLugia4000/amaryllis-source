-- Section: Application identity | Canonical local configuration fields and legacy input migration.
-- Three layers each record the core a computer belongs to, under distinct names:
--   /config.json, the boot config read before any app:  boot_core_id
--   the install receipt in /avionics/config.json:       install.installer_core_id
--                                                        (and install.installer_computer_id)
--   the running app's /avionics/config.json:            app_core_id
-- This module migrates the app and receipt names from their earlier spellings.
-- Boot-config readers accept the earlier core_id themselves, because they run
-- before or without this module.
local Identity={}
Identity.fields={
    computerId={'computerID','computer_id'},
    app_core_id={'coreId','coreID','core_id'},
    label={'computerLabel','computer_label'},
    role={'fleet_role'},
}
-- Install receipt ID fields and their earlier names; the receipt's other fields keep theirs.
Identity.receiptFields={
    installer_core_id={'coreID'},
    installer_computer_id={'computerID'},
}
local ID_FIELDS={computerId=true,app_core_id=true,installer_core_id=true,installer_computer_id=true}
-- Summary: Resolve one table's canonical fields from their aliases; nil and a reason on a conflict.
-- IDs are integers from 0 through 65535; labels/roles are nonblank strings of at most 128 bytes.
local function resolve(config,fields,kind)
    local resolved={}
    for canonical,aliases in pairs(fields) do
        local value=config[canonical]
        for _,alias in ipairs(aliases) do
            local candidate=config[alias]
            if candidate~=nil then
                if value~=nil and value~=candidate then
                    return nil,'CONFLICTING '..kind..' IDENTITY: '..canonical..' / '..alias
                end
                value=candidate
            end
        end
        if value~=nil then
            local valid=ID_FIELDS[canonical] and type(value)=='number' and value==value and value%1==0 and value>=0 and value<=65535
                or not ID_FIELDS[canonical] and type(value)=='string' and #value>=1 and #value<=128 and value:match('%S') and not value:find('[%c]')
            if not valid then return nil,'INVALID '..kind..' IDENTITY: '..canonical end
        end
        resolved[canonical]=value
    end
    return resolved
end
-- Summary: Resolve legacy identity names into canonical fields, including the install receipt's IDs.
-- Reads one config object, rejects conflicting aliases before mutation, then removes legacy spellings in place.
-- Each application retains its role, receipt and hardware validation.
function Identity.normalize(config)
    if type(config)~='table' then return nil,'APPLICATION CONFIG MUST BE AN OBJECT' end
    local resolved,why=resolve(config,Identity.fields,'APPLICATION')
    if not resolved then return nil,why end
    local receipt=type(config.install)=='table' and config.install or nil
    local receiptResolved
    if receipt then
        receiptResolved,why=resolve(receipt,Identity.receiptFields,'RECEIPT')
        if not receiptResolved then return nil,why end
    end
    for canonical,aliases in pairs(Identity.fields) do
        config[canonical]=resolved[canonical]
        for _,alias in ipairs(aliases) do config[alias]=nil end
    end
    if receipt then
        for canonical,aliases in pairs(Identity.receiptFields) do
            receipt[canonical]=receiptResolved[canonical]
            for _,alias in ipairs(aliases) do receipt[alias]=nil end
        end
    end
    return config
end
return Identity
