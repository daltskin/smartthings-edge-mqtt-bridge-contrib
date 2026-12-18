-- Offline test of the washer-bridge driver (stubbed SmartThings libs).
-- node st-edge/test/run.js test/washer_driver_test.lua
local emitted, template = {}, nil
local function attr(name) return function(v) return { attr = name, value = v } end end
package.loaded["log"] = { info = function() end, warn = function() end }
package.loaded["st.capabilities"] = {
  ["advancelegend34283.washerMirror"] = { ID = "W", machineState = attr("machineState"),
    jobState = attr("jobState"), completionTime = attr("completionTime"),
    commands = { setMachineState = { NAME = "setMachineState" }, setJobState = { NAME = "setJobState" },
      setCompletionTime = { NAME = "setCompletionTime" } } },
}
package.loaded["st.driver"] = function(_, t)
  template = t
  return { run = function() end, get_devices = function() return {} end }
end
dofile("drivers/washer-bridge/src/init.lua")
local dev = { emit_event = function(_, e) emitted[#emitted + 1] = e end }
local h = template.capability_handlers.W
h.setMachineState(nil, dev, { args = { value = "pause" } })
h.setJobState(nil, dev, { args = { value = "wash" } })
h.setCompletionTime(nil, dev, { args = { value = "2026-12-17T07:16:16Z" } })
assert(emitted[1].attr == "machineState" and emitted[1].value == "pause")
assert(emitted[2].attr == "jobState" and emitted[2].value == "wash")
assert(emitted[3].attr == "completionTime" and emitted[3].value == "2026-12-17T07:16:16Z")
h.setJobState(nil, dev, { args = {} })
assert(#emitted == 3, "empty value must be ignored")
print("OK - washer driver tests passed")
