-- Offline test of patches/zwave-window-treatment/qubino_guard.lua
-- node st-edge/test/run.js test/qubino_guard_test.lua
local warns = {}
package.loaded["log"] = { info = function() end, warn = function(m) warns[#warns + 1] = m end }
local function msg(kind) return function(_, args) return { kind = kind, args = args or {} } end end
package.loaded["st.zwave.CommandClass.SwitchMultilevel"] = function()
  return { Set = msg("Set"), Get = msg("Get"), StopLevelChange = msg("Stop") }
end
package.loaded["st.zwave.CommandClass.Meter"] = function()
  return { Get = msg("MeterGet"), scale = { electric_meter = { WATTS = 2 } } }
end
local hook
package.loaded["st_bridge"] = { on_event = function(fn) hook = fn end }

-- simulated clock + device thread
local now = 1000
os.time = function() return now end
local timers = {}
local function advance(sec)
  local target = now + sec
  while true do
    table.sort(timers, function(a, b) return a.at < b.at end)
    local t = timers[1]
    if not t or t.at > target then break end
    table.remove(timers, 1)
    now = t.at
    t.fn()
  end
  now = target
end

local M = dofile("patches/zwave-window-treatment/qubino_guard.lua")
assert(hook == M.on_event, "on_event registered")

local function new_device(level)
  local d = { id = "sh1", label = "Children's Room Shutter", sent = {}, level = level }
  d.thread = { call_with_delay = function(_, sec, fn) timers[#timers + 1] = { at = now + sec, fn = fn } end }
  function d:send(m) self.sent[#self.sent + 1] = m; if self.on_send then self:on_send(m) end end
  function d:get_latest_state(comp, cap, attr) if cap == "windowShadeLevel" then return self.level end end
  function d:emit(cap, attr, v)
    local prev = cap == "windowShadeLevel" and self.level or nil
    if cap == "windowShadeLevel" then self.level = v end
    hook(self, "main", cap, attr, v, prev)
  end
  return d
end
local function kinds(d)
  local t = {}
  for _, m in ipairs(d.sent) do t[#t + 1] = m.kind .. (m.args.value and ("(" .. m.args.value .. ")") or "") end
  return table.concat(t, " ")
end

-- 1) Failure: closed (0), open command, module instantly reports 99 with 0 W, no movement.
--    Guard: down (Set 0) -> module reports 0 after a few seconds -> Set 99 again -> moves.
do
  timers, warns = {}, {}
  local d = new_device(0)
  local believed = 99 -- the module's (wrong) internal position
  function d:on_send(m)
    if m.kind == "Set" then
      local v = m.args.value
      if v == 99 and believed == 99 then
        self:emit("windowShade", "windowShade", "open"); self:emit("windowShadeLevel", "shadeLevel", 100)
      elseif v == 0 and believed == 99 then
        -- relay down, shutter already at the bottom: 0 W, after 5 s "click" + report 0
        d.thread:call_with_delay(5, function()
          believed = 0
          self:emit("windowShade", "windowShade", "closed"); self:emit("windowShadeLevel", "shadeLevel", 0)
        end)
      elseif v == 99 and believed == 0 then
        self.moving = true
        self:emit("powerMeter", "power", 130); self:emit("windowShade", "windowShade", "opening")
        d.thread:call_with_delay(23, function()
          believed = 99; self.moving = false
          self:emit("powerMeter", "power", 0)
          self:emit("windowShade", "windowShade", "open"); self:emit("windowShadeLevel", "shadeLevel", 100)
        end)
      end
    elseif m.kind == "MeterGet" then
      self:emit("powerMeter", "power", self.moving and 130 or 0)
    end
  end
  M.commanded(d, 99); d:send({ kind = "Set", args = { value = 99 } })
  advance(1)
  assert(not kinds(d):find("Set%(0%)"), "no recovery before the power check: " .. kinds(d))
  advance(1)
  assert(kinds(d):find("Set%(99%) MeterGet Set%(0%)"), "fast recovery down within 2 s: " .. kinds(d))
  advance(30)
  local k = kinds(d)
  assert(k:find("Set%(0%).*Set%(99%)"), "target resent after calibration: " .. k)
  advance(30)
  assert(M.states[d.id] == nil, "guard finished")
  assert(d.level == 100, "shutter up")
  local w = table.concat(warns, "\n")
  assert(w:find("nem indult el") and w:find("véghelyzet") and w:find("újraküldés után elindult"), w)
  print("ok 1: failure -> calibrate down -> resend up\n" .. w)
end

-- 2) Normal open: power reported -> no recovery.
do
  timers, warns = {}, {}
  local d = new_device(0)
  function d:on_send(m)
    if m.kind == "Set" and m.args.value == 99 then
      self:emit("powerMeter", "power", 130); self:emit("windowShade", "windowShade", "opening")
      d.thread:call_with_delay(23, function()
        self:emit("powerMeter", "power", 0); self:emit("windowShadeLevel", "shadeLevel", 100)
      end)
    end
  end
  M.commanded(d, 99); d:send({ kind = "Set", args = { value = 99 } })
  advance(60)
  assert(kinds(d) == "Set(99)", "only the command: " .. kinds(d))
  assert(#warns == 0 and M.states[d.id] == nil)
  print("ok 2: normal open untouched")
end

-- 3) Already open + open command, and small move: not watched.
do
  timers, warns = {}, {}
  local d = new_device(100)
  M.commanded(d, 99); advance(20)
  assert(M.states[d.id] == nil and #d.sent == 0)
  d.level = 50; M.commanded(d, 60); advance(20)
  assert(M.states[d.id] == nil and #d.sent == 0)
  print("ok 3: no-op cases")
end

-- 4) Failure on close (module believes it is at the bottom: instant "0"): calibrate up (module
--    never reports -> timeout), resend close, still instant "0" -> logged, stops (single round).
do
  timers, warns = {}, {}
  local d = new_device(100)
  function d:on_send(m)
    if m.kind == "Set" and m.args.value == 0 then self:emit("windowShadeLevel", "shadeLevel", 0) end
  end
  M.commanded(d, 0); d:send({ kind = "Set", args = { value = 0 } })
  advance(9)
  assert(kinds(d):find("^Set%(0%) MeterGet MeterGet Set%(99%)"), "calibrate up: " .. kinds(d))
  advance(80)
  local k = kinds(d)
  assert(k:find("Set%(99%).*Set%(0%)"), "resend close after timeout: " .. k)
  advance(30)
  assert(M.states[d.id] == nil)
  local w = table.concat(warns, "\n")
  assert(w:find("időtúllépés") and w:find("újraküldés után sem indult el"), w)
  local n = 0; for _ in k:gmatch("Set%(") do n = n + 1 end
  assert(n == 3, "exactly one recovery round: " .. k)
  print("ok 4: close failure, timeout, single retry")
end

-- 6) Shutter physically already at the target (HA showed "open", but it was down): close ->
--    module runs the relay, 0 W, reports 0 only after 5 s -> no recovery.
do
  timers, warns = {}, {}
  local d = new_device(100)
  function d:on_send(m)
    if m.kind == "Set" and m.args.value == 0 then
      d.thread:call_with_delay(5, function() self:emit("windowShadeLevel", "shadeLevel", 0) end)
    end
  end
  M.commanded(d, 0); d:send({ kind = "Set", args = { value = 0 } })
  advance(60)
  assert(kinds(d) == "Set(0) MeterGet", "no recovery: " .. kinds(d))
  assert(M.states[d.id] == nil and table.concat(warns):find("már ott volt"), table.concat(warns))
  print("ok 6: already there (late report) -> untouched")
end

-- 5) Pause during recovery cancels it.
do
  timers, warns = {}, {}
  local d = new_device(0)
  M.commanded(d, 99); d:emit("windowShadeLevel", "shadeLevel", 100); advance(9)
  assert(M.states[d.id] and M.states[d.id].phase == "recover")
  M.cancel(d); local before = #d.sent; advance(90)
  assert(#d.sent == before, "nothing after cancel")
  print("ok 5: pause cancels")
end
-- Fali kapcsolós modul: hibás állapotban (belső pozíció 99, valójában lent) a fel-nyomásra a modul
-- SET 99-et küld a hubnak és azonnal 99-et jelent, a motor áll. A hívó dönti el a sorrendet.
local function wall_device(report_first)
  local d = new_device(0)
  local believed = 99
  function d:press(v)
    local function rep() if v == 99 and believed == 99 then self:emit("windowShadeLevel", "shadeLevel", 100) end end
    if report_first then rep(); M.device_set(self, v == 99 and 255 or v) else M.device_set(self, v == 99 and 255 or v); rep() end
  end
  function d:on_send(m)
    if m.kind == "Set" then
      local v = m.args.value
      if v == 99 and believed == 99 then
        self:emit("windowShadeLevel", "shadeLevel", 100)
      elseif v == 0 and believed == 99 then
        d.thread:call_with_delay(5, function() believed = 0; self:emit("windowShadeLevel", "shadeLevel", 0) end)
      elseif v == 99 and believed == 0 then
        self.moving = true
        self:emit("powerMeter", "power", 130); self:emit("windowShade", "windowShade", "opening")
        d.thread:call_with_delay(23, function()
          believed = 99; self.moving = false
          self:emit("powerMeter", "power", 0); self:emit("windowShadeLevel", "shadeLevel", 100)
        end)
      end
      -- a hub-parancs visszhangja (ha a modul ilyenkor is SET-et küldene): nem indíthat új őrzést
      M.device_set(self, v)
    elseif m.kind == "MeterGet" then
      self:emit("powerMeter", "power", self.moving and 130 or 0)
    end
  end
  return d
end

-- 7) + 8) Fali kapcsoló, hibás eset (a hamis jelentés a SET előtt, ill. után): kalibrál, felhúzza.
for _, report_first in ipairs({ true, false }) do
  timers, warns, M.states, M.last_change, M.last_cmd_t, M.last_run_t = {}, {}, {}, {}, {}, {}
  local d = wall_device(report_first)
  d:press(99)
  advance(3)
  assert(kinds(d):find("^MeterGet Set%(0%)"), "fast recovery from wall press: " .. kinds(d))
  advance(60)
  assert(kinds(d):find("Set%(0%).*Set%(99%)"), "resend: " .. kinds(d))
  assert(M.states[d.id] == nil and d.level == 100, "shutter up")
  local w = table.concat(warns, "\n")
  assert(w:find("kapcsolóról nem indult el") and w:find("újraküldés után elindult"), w)
  print("ok " .. (report_first and 7 or 8) .. ": wall press failure (report " .. (report_first and "before" or "after") .. " SET)\n" .. w)
end

-- 9) Fali kapcsoló, rendes mozgás: nem nyúl hozzá, csak naplózza, hogy elindult.
do
  timers, warns, M.states, M.last_change, M.last_cmd_t, M.last_run_t = {}, {}, {}, {}, {}, {}
  local d = new_device(0)
  M.device_set(d, 255)
  d:emit("powerMeter", "power", 120); d:emit("windowShade", "windowShade", "opening")
  advance(30)
  assert(#d.sent == 0 and M.states[d.id] == nil, kinds(d))
  assert(table.concat(warns):find("kapcsolóról 0 %-> 99: elindult"), table.concat(warns))
  print("ok 9: wall press normal")
end

-- 10) Köztes szint (megállítás), kis elmozdulás, futó őrzés alatti SET: nem figyel / nem írja felül.
do
  timers, warns, M.states, M.last_change, M.last_cmd_t, M.last_run_t = {}, {}, {}, {}, {}, {}
  local d = new_device(0)
  M.device_set(d, 40); assert(M.states[d.id] == nil, "mid level ignored")
  d.level = 90; M.device_set(d, 99); assert(M.states[d.id] == nil, "small move ignored")
  d.level = 0; M.commanded(d, 99); local s = M.states[d.id]
  M.device_set(d, 0); assert(M.states[d.id] == s, "running guard kept")
  print("ok 10: wall SET ignored cases")
end

-- 11) 2026-11-15 10:23: fali fel-nyomás hibás állapotban, a kalibráló menet a 8 s-os ellenőrzésen túl
--     tart (a modul 10 s-mal jelent). A régi kör időzítője nem szakíthatja félbe; a kalibráló
--     menetben a modul a célszintet a teljesítmény-esemény ELŐTT jelenti (mozgás közben), ezt nem
--     vehetjük véghelyzetnek. A sikeres felhúzás végén érkező modul-SET nem indíthat új őrzést.
do
  timers, warns, M.states, M.last_change, M.last_cmd_t, M.last_run_t = {}, {}, {}, {}, {}, {}
  local d = new_device(0)
  local believed = 99
  function d:on_send(m)
    if m.kind == "Set" then
      local v = m.args.value
      if v == 0 and believed == 99 then
        -- a modul azt hiszi, fent van: a relé lefelé jár (a redőny már lent van), 10 s múlva kalibrál
        d.thread:call_with_delay(10, function() believed = 0; self:emit("windowShadeLevel", "shadeLevel", 0) end)
      elseif v == 99 and believed == 0 then
        -- valódi menet: az upstream driver előbb a célszintet, utána a teljesítményt adja ki
        self.moving = true
        self:emit("windowShade", "windowShade", "opening"); self:emit("windowShadeLevel", "shadeLevel", 99)
        self:emit("powerMeter", "power", 126)
        d.thread:call_with_delay(23, function()
          believed = 99; self.moving = false
          self:emit("powerMeter", "power", 0); self:emit("windowShadeLevel", "shadeLevel", 100)
          -- a modul a menet végén SET-et küld (nem kapcsolónyomás)
          d.thread:call_with_delay(2, function() M.device_set(self, 99) end)
        end)
      end
    elseif m.kind == "MeterGet" then
      self:emit("powerMeter", "power", self.moving and 126 or 0)
    end
  end
  d:emit("windowShadeLevel", "shadeLevel", 100); M.device_set(d, 255)
  advance(120)
  local k = kinds(d)
  local sets = {}; for v in k:gmatch("Set%((%d+)%)") do sets[#sets + 1] = v end
  assert(table.concat(warns):find("kapcsolóról nem indult el"), table.concat(warns, " | "))
  assert(table.concat(sets, ",") == "0,99", "egy kalibrálás, egy felhúzás, semmi más: " .. k)
  assert(d.level == 100 and M.states[d.id] == nil, "fent")
  local w = table.concat(warns, "\n")
  assert(not w:find("sem indult el") and w:find("újraküldés után elindult"), w)
  print("ok 11: 2026-11-15 regression\n" .. w)
end

-- 12) Kalibráló menet, amelyben a motor ténylegesen jár (a modul a célszintet azonnal jelenti):
--     csak a menet végén (0 W + véghelyzet) küldi újra a célt.
do
  timers, warns, M.states, M.last_change, M.last_cmd_t, M.last_run_t = {}, {}, {}, {}, {}, {}
  local d = new_device(0)
  function d:on_send(m)
    if m.kind == "Set" and m.args.value == 0 and not self.down then
      self.down = true; self.moving = true
      self:emit("windowShade", "windowShade", "closing"); self:emit("windowShadeLevel", "shadeLevel", 0)
      self:emit("powerMeter", "power", 107)
      d.thread:call_with_delay(20, function() self.moving = false; self:emit("powerMeter", "power", 0) end)
    elseif m.kind == "MeterGet" then
      self:emit("powerMeter", "power", self.moving and 107 or 0)
    end
  end
  M.commanded(d, 99); d:emit("windowShadeLevel", "shadeLevel", 100); advance(3)
  assert(kinds(d):find("Set%(0%)$"), "recovery started: " .. kinds(d))
  advance(15)
  assert(not kinds(d):find("Set%(99%)"), "no resend while the motor runs: " .. kinds(d))
  advance(10)
  assert(kinds(d):find("Set%(0%).*Set%(99%)"), "resend after the run: " .. kinds(d))
  print("ok 12: recovery waits for the motor")
end

-- 13) 2026-11-17 15:46: Bedroom Shutter esti leengedés (close), a modul 2,1 s-mal jelent hamis 0-t,
--     0 W: ez még hibás jelentés -> felfelé kalibrál, majd újra le.
do
  timers, warns, M.states, M.last_change, M.last_cmd_t, M.last_run_t = {}, {}, {}, {}, {}, {}
  local d = new_device(100)
  local believed = 0 -- a modul azt hiszi, lent van (valójában fent)
  function d:on_send(m)
    if m.kind == "Set" then
      local v = m.args.value
      if v == 0 and believed == 0 then
        d.thread:call_with_delay(2.1, function() self:emit("windowShadeLevel", "shadeLevel", 0) end)
      elseif v == 99 and believed == 0 then
        d.thread:call_with_delay(5, function() believed = 99; self:emit("windowShadeLevel", "shadeLevel", 100) end)
      elseif v == 0 and believed == 99 then
        self.moving = true
        self:emit("windowShade", "windowShade", "closing"); self:emit("windowShadeLevel", "shadeLevel", 0)
        self:emit("powerMeter", "power", 130)
        d.thread:call_with_delay(23, function() believed = 0; self.moving = false; self:emit("powerMeter", "power", 0) end)
      end
    elseif m.kind == "MeterGet" then
      self:emit("powerMeter", "power", self.moving and 130 or 0)
    end
  end
  M.commanded(d, 0); d:send({ kind = "Set", args = { value = 0 } })
  advance(90)
  local k = kinds(d)
  local sets = {}; for v in k:gmatch("Set%((%d+)%)") do sets[#sets + 1] = v end
  assert(table.concat(sets, ",") == "0,99,0", "le, kalibrálás fel, újra le: " .. k)
  local w = table.concat(warns, " | ")
  assert(w:find("parancsra nem indult el") and w:find("újraküldés után elindult"), w)
  print("ok 13: 2026-11-17 bedroom close, fake report after 2.1 s")
end

-- 14) 2026-11-22 07:35: fali fel-nyomás hibás állapotban; a kalibrálás 7,5 s-mal ér véget, így az
--     újraküldés (+1 s) az első kör 8 s-os ellenőrzése UTÁN menne. Az ellenőrzés nem zárhatja le.
do
  timers, warns, M.states, M.last_change, M.last_cmd_t, M.last_run_t = {}, {}, {}, {}, {}, {}
  local d = new_device(0)
  local believed = 99
  function d:on_send(m)
    if m.kind == "Set" then
      local v = m.args.value
      if v == 0 and believed == 99 then
        -- a kalibráló menet vége 1,5 + 6 = 7,5 s-mal: az újraküldés 8,5 s-kor, a 8 s-os ellenőrzés közte
        d.thread:call_with_delay(6, function() believed = 0; self:emit("windowShadeLevel", "shadeLevel", 0) end)
      elseif v == 99 and believed == 0 then
        self.moving = true
        self:emit("windowShade", "windowShade", "opening"); self:emit("windowShadeLevel", "shadeLevel", 99)
        self:emit("powerMeter", "power", 130)
        d.thread:call_with_delay(22, function()
          believed = 99; self.moving = false
          self:emit("powerMeter", "power", 0); self:emit("windowShadeLevel", "shadeLevel", 100)
        end)
      end
    elseif m.kind == "MeterGet" then
      self:emit("powerMeter", "power", self.moving and 130 or 0)
    end
  end
  M.device_set(d, 255); d:emit("windowShadeLevel", "shadeLevel", 100)
  advance(90)
  local k = kinds(d)
  local sets = {}; for v in k:gmatch("Set%((%d+)%)") do sets[#sets + 1] = v end
  assert(table.concat(sets, ",") == "0,99", "kalibrálás, majd újraküldés: " .. k .. " | " .. table.concat(warns, " | "))
  assert(d.level == 100 and not table.concat(warns):find("sem indult el"), table.concat(warns, " | "))
  print("ok 14: 2026-11-22 resend not cancelled by the first round's check")
end

-- 15) 2026-12-15 15:10: esti leengedés (lámpa), a modul azt hiszi, lent van (valójában fent). Le-parancsra
--     azonnal 0-t jelent; a kalibráló fel-parancsra ~1 s-mal 100-at jelent (a relé még jár), a
--     kalibráló kattanás csak 5 s-mal jön. A kattanás előtt újraküldött le-parancs hatástalan.
do
  timers, warns, M.states, M.last_change, M.last_cmd_t, M.last_run_t = {}, {}, {}, {}, {}, {}
  local d = new_device(100)
  local believed, cal_at = 0, nil
  function d:on_send(m)
    if m.kind == "Set" then
      local v = m.args.value
      if v == 99 and believed == 0 then
        cal_at = now + 5 -- a relé 5 s-ig jár, utána kalibrál
        d.thread:call_with_delay(1, function() self:emit("windowShadeLevel", "shadeLevel", 100) end)
        d.thread:call_with_delay(5, function() believed = 99 end)
      elseif v == 0 and believed == 0 then
        self:emit("windowShadeLevel", "shadeLevel", 0) -- hamis azonnali "lent"
      elseif v == 0 and believed == 99 then
        self.moving = true
        self:emit("windowShade", "windowShade", "closing"); self:emit("windowShadeLevel", "shadeLevel", 0)
        self:emit("powerMeter", "power", 129)
        d.thread:call_with_delay(23, function() believed = 0; self.moving = false; self:emit("powerMeter", "power", 0) end)
      end
    elseif m.kind == "Get" then
      self:emit("windowShadeLevel", "shadeLevel", believed == 99 and 100 or self.level)
    elseif m.kind == "MeterGet" then
      self:emit("powerMeter", "power", self.moving and 129 or 0.4)
    end
  end
  M.commanded(d, 0); d:send({ kind = "Set", args = { value = 0 } })
  advance(90)
  local k = kinds(d)
  local sets = {}; for v in k:gmatch("Set%((%d+)%)") do sets[#sets + 1] = v end
  assert(table.concat(sets, ",") == "0,99,0", "le, kalibrálás fel, újra le: " .. k)
  local w = table.concat(warns, " | ")
  assert(w:find("újraküldés után elindult") and not w:find("sem indult el"), w)
  print("ok 15: 2026-12-15 early end report during calibration ignored")
end
print("ALL OK")
