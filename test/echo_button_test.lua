-- Offline test of the echo-button driver (stubbed SmartThings libs).
-- node st-edge/test/run.js test/echo_button_test.lua
local last, delayed, template = {}, {}, nil
local function ev(a, v) return function() return { a = a, v = v } end end
package.loaded["st.capabilities"] = {
  switch = { ID = "switch", switch = { on = ev("switch", "on"), off = ev("switch", "off") },
    commands = { on = { NAME = "on" }, off = { NAME = "off" } } },
  motionSensor = { ID = "motionSensor", motion = { active = ev("motion", "active"), inactive = ev("motion", "inactive") } },
}
package.loaded["st.driver"] = function(_, t) template = t; return { run = function() end } end
dofile("drivers/echo-button/src/init.lua")
local dev = { _f = {}, thread = { call_with_delay = function(_, _, fn) delayed[#delayed + 1] = fn end } }
function dev:get_field(k) return self._f[k] end
function dev:set_field(k, v) self._f[k] = v end
function dev:emit_event(e) last[e.a] = e.v end
function dev:online() end
template.lifecycle_handlers.init(nil, dev)
assert(last.switch == "off" and last.motion == "inactive", "starts released")
local h = template.capability_handlers.switch
h.on(nil, dev)
assert(last.switch == "on" and last.motion == "active", "press")
h.on(nil, dev)
delayed[1](); assert(last.switch == "on", "first timer must not cut the second press short")
delayed[2](); assert(last.switch == "off" and last.motion == "inactive", "released by itself")
h.on(nil, dev); h.off(nil, dev)
assert(last.switch == "off" and last.motion == "inactive", "manual off")
print("OK - echo button driver tests passed")
