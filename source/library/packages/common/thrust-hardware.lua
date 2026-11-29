-- Section: Thrust hardware | Shared configuration, corner observations and transmission adapter.
-- Retain the read-only lift-side contract used by the chamber-link sensor worker.
local Endpoint = require("endpoint_hardware")
return {
    lift = {
        loadConfig = Endpoint.loadConfig,
        remotePeripheral = Endpoint.remoteLiftPeripheral,
        sampleAltitude = Endpoint.sampleAltitude,
    },
    thrust = Endpoint.newThrust(),
}
