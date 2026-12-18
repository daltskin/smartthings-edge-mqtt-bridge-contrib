-- Washer mirror: one virtual LAN device carrying the state of the Samsung washer.
--
-- The washer is a cloud-connected device: no Edge driver can read it, and it has no usable
-- local API. SmartThings rules (Rules API, see drivers/washer-bridge/rules/) copy its
-- machineState, washerJobState and completionTime here; st_bridge (attached by build.py)
-- publishes them to MQTT. No SmartThings API call is made by Home Assistant for this.
-- The capability is custom on purpose: Alexa / Google cannot see it.
local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local log = require "log"

local mirror = capabilities["advancelegend34283.washerMirror"]

local function setter(attr)
  return function(_, device, command)
    local args = command.args or {}
    local value = args.value or args[1]
    if value == nil or value == "" then
      log.warn("[washer] empty " .. attr)
      return
    end
    device:emit_event(mirror[attr](tostring(value)))
  end
end

-- A driver with no devices is not started by the hub, so the device is normally created
-- with the virtual devices API (executionTarget LOCAL, this driver). Fallback only.
local function create_device(driver)
  if #driver:get_devices() > 0 then return end
  driver:try_create_device({
    type = "LAN",
    device_network_id = "washer-mirror-1",
    label = "Washer mirror",
    profile = "washer-mirror",
    manufacturer = "st_bridge",
    model = "washer-mirror",
    vendor_provided_label = "Washer mirror",
  })
end

local driver = Driver("washer", {
  discovery = function(drv) create_device(drv) end,
  lifecycle_handlers = {
    init = function(_, device) device:online() end,
  },
  capability_handlers = {
    [mirror.ID] = {
      [mirror.commands.setMachineState.NAME] = setter("machineState"),
      [mirror.commands.setJobState.NAME] = setter("jobState"),
      [mirror.commands.setCompletionTime.NAME] = setter("completionTime"),
    },
  },
})

driver:run()
