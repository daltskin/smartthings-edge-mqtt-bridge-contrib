-- Echo dashboard button: one virtual device HA can press over MQTT.
--
-- Turning the switch on reports motion for a few seconds, then both fall back by
-- themselves. Alexa routines can start on the motion (or a SmartThings rule can pass the
-- press on to another device, see drivers/echo-button/rules/). Also usable the other way:
-- a rule presses it when a cloud-only device reports something, and HA sees the motion.
-- st_bridge (attached by build.py) publishes the device to Home Assistant.
local capabilities = require "st.capabilities"
local Driver = require "st.driver"

local HOLD_S = 5

local function release(device)
  device:emit_event(capabilities.motionSensor.motion.inactive())
  device:emit_event(capabilities.switch.switch.off())
end

local function press(_, device)
  local n = (device:get_field("presses") or 0) + 1
  device:set_field("presses", n)
  device:emit_event(capabilities.switch.switch.on())
  device:emit_event(capabilities.motionSensor.motion.active())
  device.thread:call_with_delay(HOLD_S, function()
    -- a newer press has its own timer
    if device:get_field("presses") == n then release(device) end
  end)
end

-- Normally created with the virtual devices API (executionTarget LOCAL, this driver).
-- Fallback: "Scan nearby" in the SmartThings app creates one device if there is none.
local function create_device(driver)
  if #driver:get_devices() > 0 then return end
  driver:try_create_device({
    type = "LAN",
    device_network_id = "echo-button-1",
    label = "Echo dashboard button",
    profile = "echo-button",
    manufacturer = "st_bridge",
    model = "echo-button",
    vendor_provided_label = "Echo dashboard button",
  })
end

local driver = Driver("echo-button", {
  discovery = function(drv) create_device(drv) end,
  lifecycle_handlers = {
    init = function(_, device)
      device:online()
      release(device)
    end,
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = press,
      [capabilities.switch.commands.off.NAME] = function(_, device) release(device) end,
    },
  },
})

driver:run()
