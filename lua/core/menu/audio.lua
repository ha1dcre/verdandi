-- SYSTEM > AUDIO (computers only, see core/menu/system.lua): audio device, sample rate and
-- buffer for jackd. the choice goes to ~/audio.conf, and the launcher (macos/norns.sh)
-- restarts jackd. Auto reads the output format on each start and retains the
-- manual values for fallback. Failed manual configurations move to audio.conf.failed.

local util = require 'util'

local CONF = "/home/we/audio.conf"
local FAILED = "/home/we/audio.conf.failed"
local MARK = "/home/we/.norns-restart-audio"
local RATES = {44100, 48000, 88200, 96000}
local PERIODS = {64, 128, 256, 512, 1024}
local MODES = {"auto", "manual"}
local ROWS = {"INPUT", "OUTPUT", "MODE", "RATE", "BUFFER", "APPLY"}

local m = {
  pos = 1,
  inputs = {},  -- {uid=, name=}, first = the macOS default
  outputs = {},
  sel = {},     -- per row: index into its choices
  failed = false,
  applying = false,
}

local function read_conf(path)
  local c = {input = "", output = "", rate = 48000, period = 256, auto = "1"}
  local f = io.open(path)
  if f then
    c.auto = "0" -- explicit settings from before auto mode
    for line in f:lines() do
      local k, v = line:match("^(%w+)=(.*)$")
      if k == "rate" or k == "period" then c[k] = tonumber(v) or c[k]
      elseif k then c[k] = v end
    end
    f:close()
  end
  return c
end

local function devices()
  m.inputs = {{uid = "", name = "default"}}
  m.outputs = {{uid = "", name = "default"}}
  local tool = os.getenv("NORNS_AUDIO_TOOL")
  if tool == nil then return end
  local out = util.os_capture('"' .. tool .. '"', true) or ""
  for line in out:gmatch("[^\n]+") do
    local uid, name, ins, outs = line:match("^([^\t]*)\t([^\t]*)\t(%d+)\t(%d+)")
    if uid and uid ~= "" then
      if tonumber(ins) > 0 then table.insert(m.inputs, {uid = uid, name = name}) end
      if tonumber(outs) > 0 then table.insert(m.outputs, {uid = uid, name = name}) end
    end
  end
end

local function index_of(list, pred)
  for i, v in ipairs(list) do if pred(v) then return i end end
  return 1
end

local function choices(row)
  if row == 1 then return m.inputs
  elseif row == 2 then return m.outputs
  elseif row == 3 then return MODES
  elseif row == 4 then return RATES
  elseif row == 5 then return PERIODS end
end

local function value_text(row)
  local i = m.sel[row]
  local current = m.mode == 1 and m.sel[2] == m.output
  if row == 1 then return m.inputs[i].name
  elseif row == 2 then return m.outputs[i].name
  elseif row == 3 then
    if i == 1 and current and m.source then
      return "auto / " .. m.source
    end
    return MODES[i]
  end
  local rate, period = RATES[m.sel[4]], PERIODS[m.sel[5]]
  if m.sel[3] == 1 then
    if not current then return "on apply" end
    if m.source == "external" then return "external" end
    rate = tonumber(os.getenv("NORNS_AUDIO_RATE")) or rate
    period = tonumber(os.getenv("NORNS_AUDIO_PERIOD")) or period
  end
  if row == 4 then return tostring(rate) end
  return string.format("%d  %.1fms", period, period / rate * 1000)
end

-- cut text (utf-8 aware) to fit w pixels
local function fit(s, w)
  if screen.text_extents(s) <= w then return s end
  local n = utf8.len(s) or #s
  while n > 1 do
    n = n - 1
    local cut = s:sub(1, (utf8.offset(s, n + 1) or (#s + 1)) - 1) .. ".."
    if screen.text_extents(cut) <= w then return cut end
  end
  return ".."
end

local function apply()
  local f = io.open(CONF, "w")
  if f == nil then return end
  f:write("input=" .. m.inputs[m.sel[1]].uid .. "\n")
  f:write("output=" .. m.outputs[m.sel[2]].uid .. "\n")
  f:write("auto=" .. (m.sel[3] == 1 and "1" or "0") .. "\n")
  f:write("rate=" .. RATES[m.sel[4]] .. "\n")
  f:write("period=" .. PERIODS[m.sel[5]] .. "\n")
  f:close()
  os.remove(FAILED)
  local mark = io.open(MARK, "w")
  if mark then mark:close() end
  m.applying = true
  _menu.redraw()
  _norns.restart()
end

m.init = function()
  devices()
  m.source = os.getenv("NORNS_AUDIO_SOURCE")
  m.failed = not util.file_exists(CONF) and util.file_exists(FAILED)
  local c = read_conf(m.failed and FAILED or CONF)
  if m.failed then c.input, c.output = "", "" end
  m.sel[1] = index_of(m.inputs, function(d) return d.uid == c.input end)
  m.sel[2] = index_of(m.outputs, function(d) return d.uid == c.output end)
  m.output = m.sel[2]
  m.mode = (m.failed or c.auto == "1") and 1 or 2
  m.sel[3] = m.mode
  m.sel[4] = index_of(RATES, function(r) return r == c.rate end)
  m.sel[5] = index_of(PERIODS, function(p) return p == c.period end)
  m.applying = false
end

m.deinit = norns.none

m.key = function(n, z)
  if z ~= 1 or m.applying then return end
  if n == 2 then
    _menu.set_page("SYSTEM")
  elseif n == 3 and ROWS[m.pos] == "APPLY" then
    apply()
  end
end

m.enc = function(n, delta)
  if m.applying then return end
  if n == 2 then
    m.pos = util.clamp(m.pos + delta, 1, #ROWS)
  elseif n == 3 and (m.pos <= 3 or (m.pos <= 5 and m.sel[3] == 2)) then
    m.sel[m.pos] = util.clamp(m.sel[m.pos] + delta, 1, #choices(m.pos))
  end
  _menu.redraw()
end

m.redraw = function()
  screen.clear()
  for i, row in ipairs(ROWS) do
    screen.level(i == m.pos and 15 or 6)
    screen.move(0, 9 * i - 1)
    screen.text(row)
    if i <= 5 then
      screen.move(127, 9 * i - 1)
      screen.text_right(fit(value_text(i), 84))
    end
  end
  screen.level(m.applying and 10 or 4)
  screen.move(0, 62)
  if m.applying then
    screen.text("restarting audio.")
  elseif m.sel[3] == 1 and (m.pos == 4 or m.pos == 5) then
    screen.text("edit in manual mode")
  elseif m.failed and m.source == "fallback" then
    screen.text("failed: back to default")
  else
    screen.text("K3 on APPLY restarts audio")
  end
  screen.update()
end

return m
