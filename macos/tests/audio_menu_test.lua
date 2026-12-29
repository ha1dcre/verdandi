-- Run from the repository root with Lua 5.3. All writes stay in memory.
local conf = "/home/we/audio.conf"
local files, labels, values, y = {}, {}, {}
local env = {NORNS_AUDIO_SOURCE="Live", NORNS_AUDIO_RATE="44100", NORNS_AUDIO_PERIOD="128"}
local restarted = false
os.getenv = function(key) return env[key] end
os.remove = function(path) files[path] = nil end
io.open = function(path, mode)
  if mode == "w" then files[path] = "" end
  if not files[path] then return nil end
  return {
    lines = function() return files[path]:gmatch("[^\n]+") end,
    write = function(_, text) files[path] = files[path] .. text end,
    close = function() end,
  }
end
local function noop() end
package.loaded.util = {
  file_exists = function(path) return files[path] ~= nil end,
  clamp = function(n, lo, hi) return math.min(hi, math.max(lo, n)) end,
}
norns = {none = noop}
screen = {
  move = function(_, row) y = row end,
  text = function(label) labels[y] = label end,
  text_right = function(value) values[labels[y]] = value end,
  text_extents = function(s) return #s * 4 end,
  clear = noop, level = noop, update = noop,
}
_norns = {restart = function() restarted = true end}
local menu = dofile("lua/core/menu/audio.lua")
_menu = {redraw = menu.redraw}
menu.init()
menu.redraw()
assert(values.MODE == "auto / Live" and values.RATE == "44100" and values.BUFFER:match("^128 "))
menu.enc(2, 4)
menu.enc(3, 1)
assert(values.BUFFER:match("^128 "))
menu.enc(2, -2)
menu.enc(3, 1)
assert(values.MODE == "manual" and values.RATE == "48000" and values.BUFFER:match("^256 "))
menu.enc(2, 1)
menu.enc(3, 1)
menu.enc(2, 2)
menu.key(3, 1)
assert(restarted and files[conf]:match("auto=0\nrate=88200\nperiod=256"))
files[conf] = files[conf]:gsub("auto=0\n", "")
menu.init()
menu.redraw()
assert(values.MODE == "manual" and values.RATE == "88200")
menu.enc(2, -3)
menu.enc(3, -1)
assert(values.RATE == "on apply")
menu.enc(2, 3)
menu.key(3, 1)
assert(files[conf]:match("auto=1\nrate=88200\nperiod=256"))
menu.init()
menu.redraw()
assert(values.MODE == "auto / Live" and values.RATE == "44100")
print("Audio menu tests passed")
