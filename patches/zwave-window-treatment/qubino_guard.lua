-- st-edge patch: Qubino Flush Shutter "nem indult el" őrszem.
--
-- Hiba (Children's Room Shutter, 2026-11): fel-parancsra a Qubino azonnal 99-et (fent) jelent,
-- de a motor nem indul (0 W) -- a modul belső pozíciója elcsúszott, azt hiszi, már fent van.
-- Kézi megoldás eddig: le-parancs, megvárni, míg a relé kattan (a modul a véghelyzetben 0-ra
-- kalibrál), majd újra fel. Ezt csinálja automatikusan:
--  1) parancs után (open/close/setShadeLevel a main-en, ha a cél > 20 %-kal eltér az ismert
--     szinttől): ha a modul 3,5 s-on belül azt jelenti, hogy már a célnál van, 1,5 s múlva
--     teljesítményt kérdez; ha <= 1 W (áll a motor), azonnal kalibrál (~2-3 s a parancs után).
--     Tartalék: 5 s-mal teljesítmény-lekérdezés, 8 s-mal ellenőrzés. Ha a "célnál vagyok"
--     jelentés később jön (a modul járatta a relét, véghelyzetben 0 W), a redőny tényleg ott
--     volt -> nem nyúl hozzá;
--  2) kalibrálás: az ellenkező véghelyzetbe küldi (fel helyett le, le helyett fel). Mivel a
--     redőny valójában ott van, a motor nem mozdul, a modul a véghelyzetre kalibrál és jelent;
--     a jelentésre azonnal lép (tartalék: 2 s-onkénti lekérdezés; 35 s után stabil szint 0 W
--     mellett, legkésőbb 60 s);
--  3) 1 s múlva újraküldi az eredeti célt, és még egyszer ellenőrzi. Több kör nincs.
-- Fali kapcsoló (2026-11-10 délután: a gyerekszobai redőny így nem ment fel, az őrszem nem látta):
-- a kapcsolós mozgatást a modul SwitchMultilevel SET-ként küldi a hubnak (az upstream driver
-- multilevel_set_handler-e). Ha ez véghelyzetbe (0 vagy 99) szól, és épp nincs futó őrzés (a saját
-- parancsunk visszhangja ne indítson újat), ugyanígy figyelünk. Ha a modul a hamis "már ott vagyok"
-- jelentést még a SET előtt küldte (QUICK-on belül), azt az előző szinttel együtt visszamenőleg
-- vesszük figyelembe. Köztes szintre (pl. megállítás) nem figyel. A modul a hubról jött parancsokra
-- és a menetek végén is küld SET-et: ezért parancs után ECHO, motorjárás után RUN_RECENT ideig a SET
-- nem számít kapcsolónyomásnak (2026-11-15: a sikeres felhúzás végi SET-et hamis "fent"-nek vette, és
-- visszaengedte). A kalibráló menetben a véghelyzet-jelentés után friss teljesítményt kér, mert a
-- driver mozgás közben is a célszintet jelenti; egy korábbi figyelési kör időzítője nem szakíthatja
-- félbe a kalibrálást.
-- Szünet (pause) vagy új parancs megszakítja. Naplózás WARN-ként ("[qubino_guard] ..."), így a
-- HA-ban a sensor.st_bridge_..._last_log-ban látszik.
local SwitchMultilevel = (require "st.zwave.CommandClass.SwitchMultilevel")({version=3})
local Meter = (require "st.zwave.CommandClass.Meter")({version=3})
local log = require "log"

local M = {
  FAST_METER = 1.5, -- s a hamis "már ott vagyok" jelentés után: teljesítmény-lekérdezés; ha <= 1 W,
                     --   azonnal kalibrál (induló motornál az első ~1 s-ban még ~1 W-ot mér)
  METER_DELAY = 5,   -- s a parancs után: tartalék teljesítmény-lekérdezés
  CHECK_DELAY = 8,   -- s a parancs után: tartalék ellenőrzés, ha a gyors út nem döntött
  POLL = 2,          -- s: tartalék lekérdezési ütem a kalibráló menet alatt
  SETTLE_MIN = 7,    -- s: a kalibráló menetben ennyi előtt a véghelyzet-jelentést nem fogadjuk el. A modul
                     --   a célt azonnal is jelentheti, a relé viszont még jár; a kalibráló kattanás
                     --   4,1-6,1 s-mal jön (11-22: 4,6 s, 12-15 reggel: 6,1 s). 2026-12-15 este 4,1 s-nál
                     --   küldte újra a célt kattanás előtt, ezért a kalibrálás elmaradt.
  STABLE_MIN = 35,   -- s: ennyi után elég a stabil szint 0 W mellett (teljes menet ~25 s)
  TIMEOUT = 60,      -- s: legkésőbb ekkor újraküldés
  RESEND_DELAY = 1,  -- s: a kalibráló menet vége és az újraküldés között
  QUICK = 3.5,       -- s: a hibás "már ott vagyok" jelentés ennyin belül jön a parancs után (többnyire
                     --   azonnal, de 2026-11-17-én a hálószobai redőny lefelé 2,1 s-mal jelentett)
  MIN_DIFF = 20,     -- %: kisebb mozgásnál nem figyel (rövid menetnél a 0 W nem bizonyít semmit)
  ECHO = 60,         -- s: a saját (vagy hubról jött) parancs után a modul SET-jeit nem vesszük kapcsolónak
  RUN_RECENT = 30,   -- s: ha a motor ennyin belül járt, a modul SET-je nem kapcsolós hibajel
}
M.states = {} -- device_id -> állapot (teszthez is)
M.last_change = {} -- device_id -> {from, to, t}: a main shadeLevel utolsó változása
M.last_cmd_t = {}  -- device_id -> utolsó parancs (hubról vagy az őrszemtől) ideje
M.last_run_t = {}  -- device_id -> utolsó > 1 W mérés ideje

local function send_set(dev, value)
  M.last_cmd_t[dev.id] = M.now()
  dev:send(SwitchMultilevel:Set({value = value}))
end

local function norm(level) return level >= 99 and 100 or level end
local function label(dev) return tostring(dev.label or dev.id) end

local function alive(dev, s) return M.states[dev.id] == s end

-- Másodperc-tört pontosságú idő, ha van (hubon a luasocket), különben os.time().
local okso, socket = pcall(require, "socket")
function M.now()
  if okso and type(socket) == "table" and socket.gettime then return socket.gettime() end
  return os.time()
end

-- Hibás eset: a modul AZONNAL (QUICK-on belül) a célt jelenti, és nem mozog. Ha a jelentés
-- később jön (a modul járatta a relét, és a véghelyzetben 0 W-ot látott), a redőny valójában
-- már a célnál volt (pl. lent volt, de "fent"-nek látszott) -> nincs mit javítani.
local function instant_fake(s)
  return s.first_lv ~= nil and s.first_lv_t <= M.QUICK and math.abs(s.first_lv - norm(s.target)) <= 2
end

local function shade_level(dev)
  local ok, v = pcall(dev.get_latest_state, dev, "main", "windowShadeLevel", "shadeLevel")
  return ok and type(v) == "number" and v or nil
end

local function get_power(dev)
  dev:send(Meter:Get({scale = Meter.scale.electric_meter.WATTS}))
end

local start_recovery

local function watch(dev, s)
  s.moved = false
  s.t0, s.first_lv, s.first_lv_t = M.now(), nil, nil
  -- Minden figyelési kör saját azonosítót kap: egy korábbi kör időzítője (pl. a kalibráló menet
  -- alatt, vagy az újraküldés után) nem dönthet az aktuális kör helyett.
  s.gen = (s.gen or 0) + 1
  local gen = s.gen
  local function current() return alive(dev, s) and s.gen == gen and s.phase ~= "recover" end
  dev.thread:call_with_delay(M.METER_DELAY, function()
    if current() and not s.moved then get_power(dev) end
  end, "qubino guard meter")
  dev.thread:call_with_delay(M.CHECK_DELAY, function()
    if not current() then return end
    if s.moved then
      if s.phase == "retry" then
        log.warn(string.format("[qubino_guard] %s: újraküldés után elindult (cél %d)", label(dev), s.target))
      elseif s.source == "kapcsoló" then
        log.warn(string.format("[qubino_guard] %s: kapcsolóról %d -> %d: elindult", label(dev), s.prior, s.target))
      end
      M.states[dev.id] = nil
    elseif not instant_fake(s) then
      log.warn(string.format("[qubino_guard] %s: %s %d: nem mozgott, de nem azonnali hamis jelentés (első szint %s, %s s, %s W) -> rendben, már ott volt",
        label(dev), s.phase == "retry" and "újraküldött cél" or "cél", s.target, tostring(s.first_lv),
        s.first_lv_t and string.format("%.1f", s.first_lv_t) or "-", tostring(s.power)))
      M.states[dev.id] = nil
    elseif s.phase == "watch" then
      start_recovery(dev, s)
    else
      log.warn(string.format("[qubino_guard] %s: újraküldés után sem indult el (cél %d, szint %s, %s W)",
        label(dev), s.target, tostring(s.last_level), tostring(s.power)))
      M.states[dev.id] = nil
    end
  end, "qubino guard check")
end

local function resend(dev, s, why)
  s.phase = "retry"
  -- A korábbi figyelési kör időzítői innentől érvénytelenek: az újraküldésig hátralévő RESEND_DELAY
  -- alatt az első kör 8 s-os ellenőrzése nem zárhatja le az őrzést (2026-11-22: emiatt maradt el
  -- az újraküldés, kézzel kellett felhúzni).
  s.gen = (s.gen or 0) + 1
  log.warn(string.format("[qubino_guard] %s: kalibráló menet vége (%s, %.1f s, szint %s) -> cél %d újraküldése",
    label(dev), why, M.now() - s.rec_t0, tostring(s.last_level), s.target))
  dev.thread:call_with_delay(M.RESEND_DELAY, function()
    if not alive(dev, s) then return end
    watch(dev, s) -- előbb: a válasz-események már az új körbe számítsanak
    send_set(dev, s.target)
  end, "qubino guard resend")
end

local function poll(dev, s)
  dev.thread:call_with_delay(M.POLL, function()
    if not alive(dev, s) or s.phase ~= "recover" then return end
    local el = M.now() - s.rec_t0
    local lv = s.last_level
    local at_end = type(lv) == "number" and ((s.opp == 0 and lv <= 1) or (s.opp == 99 and lv >= 99))
    local still = (s.power or 0) <= 1
    if el >= M.SETTLE_MIN and still and at_end then
      return resend(dev, s, "véghelyzet")
    elseif el >= M.STABLE_MIN and still and lv ~= nil and lv == s.poll_level then
      return resend(dev, s, "stabil szint")
    elseif el >= M.TIMEOUT then
      return resend(dev, s, "időtúllépés")
    end
    s.poll_level = lv
    dev:send(SwitchMultilevel:Get({}))
    get_power(dev)
    poll(dev, s)
  end, "qubino guard poll")
end

start_recovery = function(dev, s)
  s.phase = "recover"
  s.gen = (s.gen or 0) + 1 -- a figyelési kör időzítői a kalibrálás alatt nem döntenek
  s.rec_t0 = M.now()
  s.opp = norm(s.target) > s.prior and 0 or 99
  s.last_level, s.poll_level, s.end_seen = nil, nil, nil
  log.warn(string.format("[qubino_guard] %s: %d -> %d %s nem indult el (%s W, jelentett szint %s) -> %s, majd újra",
    label(dev), s.prior, s.target, s.source == "kapcsoló" and "kapcsolóról" or "parancsra", tostring(s.power),
    tostring(shade_level(dev)), s.opp == 0 and "le" or "fel"))
  send_set(dev, s.opp)
  poll(dev, s)
end

--- Az aldriver window_shade_level_change-éből hívva, a main komponens parancsai előtt.
function M.commanded(dev, level)
  M.last_cmd_t[dev.id] = M.now()
  local prior = shade_level(dev)
  if prior == nil or math.abs(norm(level) - prior) <= M.MIN_DIFF then
    M.states[dev.id] = nil
    return
  end
  local s = { target = level, prior = prior, phase = "watch", source = "parancs" }
  M.states[dev.id] = s
  watch(dev, s)
end

-- Az első (nem kalibráló) szintjelentés a parancs után: ha azonnali hamis "célnál vagyok",
-- FAST_METER múlva teljesítményt kérdez.
local function first_level(dev, s, value, dt)
  s.first_lv, s.first_lv_t = value, dt
  if s.phase == "watch" and instant_fake(s) then
    dev.thread:call_with_delay(M.FAST_METER, function()
      if not alive(dev, s) or s.phase ~= "watch" or s.moved then return end
      s.fast_req_t = M.now()
      get_power(dev)
    end, "qubino guard fast meter")
  end
end

--- Az aldriver multilevel_set_handler-éből hívva: a modul SwitchMultilevel SET-et küldött a hubnak
--- (fali kapcsolós mozgatás). Csak véghelyzetre és csak akkor figyel, ha nincs futó őrzés.
function M.device_set(dev, level)
  if type(level) ~= "number" or M.states[dev.id] ~= nil then return end
  if level > 99 then level = 99 end
  if level ~= 0 and level ~= 99 then return end
  -- A modul a hubról jött parancsokra és a menetek végén is küldhet SET-et: ez nem kapcsolónyomás,
  -- és a frissen lefutott menet utáni "célnál vagyok" sem hamis jelentés.
  local now = M.now()
  if now - (M.last_cmd_t[dev.id] or -1e9) < M.ECHO or now - (M.last_run_t[dev.id] or -1e9) < M.RUN_RECENT then
    return
  end
  local prior = shade_level(dev)
  local lc = M.last_change[dev.id]
  local early = lc ~= nil and M.now() - lc.t <= M.QUICK and math.abs(lc.to - norm(level)) <= 2
  if early then prior = lc.from end -- a hamis jelentés megelőzte a SET-et
  if type(prior) ~= "number" or math.abs(norm(level) - prior) <= M.MIN_DIFF then return end
  local s = { target = level, prior = prior, phase = "watch", source = "kapcsoló" }
  M.states[dev.id] = s
  watch(dev, s)
  if early then
    s.t0 = lc.t
    first_level(dev, s, lc.to, 0)
  end
end

--- Szünet: a futó őrzés/kalibrálás megszakítása.
function M.cancel(dev)
  M.states[dev.id] = nil
end

--- A híd minden kiadott eseményéről értesít (st_bridge.on_event).
function M.on_event(dev, comp_id, cap_id, attr, value, prev)
  if comp_id ~= "main" then return end
  if cap_id == "windowShadeLevel" and attr == "shadeLevel" and type(value) == "number"
      and type(prev) == "number" and value ~= prev then
    M.last_change[dev.id] = { from = prev, to = value, t = M.now() }
  end
  if cap_id == "powerMeter" and attr == "power" and type(value) == "number" and value > 1 then
    M.last_run_t[dev.id] = M.now()
  end
  local s = M.states[dev.id]
  if s == nil then return end
  if cap_id == "powerMeter" and attr == "power" and type(value) == "number" then
    s.power = value
    if value > 1 and s.phase ~= "recover" then s.moved = true end
    -- Kalibráló menet: a véghelyzet-jelentés után kért mérés szerint áll a motor -> újraküldés.
    -- (Ha jár, a modul még megy: a poll dönt később.)
    if s.phase == "recover" and s.end_seen then
      s.end_seen = nil
      if value <= 1 then resend(dev, s, "véghelyzet") end
    end
    -- Gyors út: hamis azonnali jelentés + a kért (későbbi) mérés szerint áll a motor.
    if value <= 1 and s.phase == "watch" and not s.moved and s.fast_req_t and M.now() >= s.fast_req_t
        and instant_fake(s) then
      s.fast_req_t = nil
      start_recovery(dev, s)
    end
  elseif cap_id == "windowShade" and attr == "windowShade" and (value == "opening" or value == "closing") then
    if s.phase ~= "recover" then s.moved = true end
  elseif cap_id == "windowShadeLevel" and attr == "shadeLevel" and type(value) == "number" then
    s.last_level = value
    if s.phase ~= "recover" and s.first_lv == nil then
      first_level(dev, s, value, M.now() - s.t0)
    elseif s.phase == "recover" and M.now() - s.rec_t0 >= M.SETTLE_MIN
        and ((s.opp == 0 and value <= 1) or (s.opp == 99 and value >= 99)) then
      -- A driver mozgás közben is a célszintet jelenti (a teljesítmény-esemény előtt), ezért a
      -- tárolt teljesítmény elavult lehet: friss mérést kérünk, és az dönt.
      s.end_seen = true
      get_power(dev)
    end
  end
end

local ok, bridge = pcall(require, "st_bridge")
if ok and type(bridge) == "table" and bridge.on_event then bridge.on_event(M.on_event) end

return M
