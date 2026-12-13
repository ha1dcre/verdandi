-- scenarios for the MIC button's input modes in lua/core/menu.lua (mic, system, app, off).
-- run from the repo root:
--   <lua 5.3> macos/tests/input_modes_test.lua
-- pulls the block out of lua/core/menu.lua and runs it with jack, the window and the file
-- that keeps "off" faked
local src = io.open("lua/core/menu.lua"):read("a")
local block = src:match("(%-%- MIC: what norns' input hears.-)\nhook%.system_post_startup")
assert(block, "input block not found")
local mic_off, kept = os.tmpname(), os.tmpname()
os.remove(mic_off)
os.remove(kept)
block = block:gsub('"/home/we/%.mic%-off"', string.format("%q", mic_off))
block = block:gsub('"/home/we/%.norns%-input"', string.format("%q", kept))

local fails = 0
local function check(cond, what)
  if not cond then
    fails = fails + 1
    print("FAIL " .. what)
  end
end

local function exists(p)
  local f = io.open(p)
  if f then f:close() end
  return f ~= nil
end

-- Crone starts with no capture routes. Count even transient connections.
package.path = "lua/?.lua;lua/core/?.lua;lua/lib/?.lua;" .. package.path
local links, calls
local function setup(with_apps, mono)
  links = {}
  calls = {capture = 0, app = {}, shown = {}}
  util = {file_exists = exists}
  _norns = {
    audio_get_input_ports = function() return {"crone:input_1", "crone:input_2"} end,
    audio_get_output_ports = function()
      if mono then return {"system:capture_1"} end
      return {"system:capture_1", "system:capture_2"}
    end,
    audio_get_port_connections = function(dst)
      local peers = {}
      for _, pair in ipairs(links) do
        if pair[2] == dst then table.insert(peers, pair[1]) end
      end
      return peers
    end,
    audio_disconnect = function(a, b)
      for i, pair in ipairs(links) do
        if (pair[1] == a and pair[2] == b) or (pair[1] == b and pair[2] == a) then
          table.remove(links, i)
          return true
        end
      end
      return false
    end,
    audio_connect = function(src, dst)
      if src:match("^system:capture_") then
        calls.capture = calls.capture + 1
        table.insert(links, {src, dst})
      end
      return true
    end,
    show_control = function(kind, n) if kind == 4 then table.insert(calls.shown, n) end end,
  }
  if with_apps then
    _norns.app_input = function(target, label) table.insert(calls.app, {target = target, label = label}) end
    _norns.monitor_out = function(on) calls.monitor = on end
  end
  audio = dofile("lua/core/audio.lua")
  _menu = {}
  load(block)()
end

local function last_app() return calls.app[#calls.app] end
local function last_shown() return calls.shown[#calls.shown] end

-- the button: MIC > SYS > OFF > MIC
setup(true)
_menu.check_mic()
audio.routing_default()
check(_menu.input == "off" and not _menu.mic_live and calls.capture == 0, "missing settings stay off")
_menu.next_input()
check(_menu.input == "mic" and _menu.mic_live and #links == 2, "explicit MIC opens capture")
check(links[1][1] == "system:capture_1" and links[2][1] == "system:capture_2", "stereo input")
check(not audio.routing_is_altered(), "MIC is not a script routing change")
audio.system_disconnect()
check(#links == 0, "system_disconnect removes MIC routes")
audio.system_connect()
check(#links == 2, "system_connect restores MIC when selected")
_menu.next_input()
check(_menu.input == "system", "MIC > SYS")
check(last_app().target == "system" and last_app().label:match("system audio"), "every app tapped, and said so")
check(#links == 0, "the mac's input unplugged while the apps play in")
check(last_shown() == 2 and not _menu.mic_live, "the button says SYS")
check(exists(mic_off), "the next start begins off (no surprise tap, no feedback)")
check(calls.monitor == false, "SYS: the apps play on, norns' monitor of them goes to TAPE only")
_menu.next_input()
check(_menu.input == "off" and last_app().target == nil and last_app().label == "off", "SYS > OFF: no tap")
check(#links == 0 and last_shown() == 0, "off: nothing plugged in, unlit")
check(calls.monitor == true, "off: the monitor is heard again")
_menu.next_input()
check(_menu.input == "mic" and #links == 2, "OFF > MIC: the input plugged back in as it was")
check(last_app().target == nil and last_shown() == 1 and not exists(mic_off), "mic: no tap, lit, kept on")
check(calls.monitor == true, "mic: the monitor is heard")

-- the menu: one app
_norns.input_chosen("app", "com.google.Chrome", "Google Chrome")
check(_menu.input == "app" and last_app().target == "com.google.Chrome" and last_app().label == "Google Chrome",
  "an app from the menu is tapped, by its name on the device")
check(#links == 0 and last_shown() == 3, "app: the mac's input out, the button says APP")
check(calls.monitor == false, "app: its monitor to TAPE only")
_menu.next_input()
check(_menu.input == "off" and last_app().target == nil, "APP > OFF")
_norns.input_chosen("system", "", "")
check(_menu.input == "system" and last_app().target == "system", "menu: all apps")
-- the tap ends on its own (no permission, jack gone): off, quietly
_norns.input_ended()
check(_menu.input == "off" and last_app().target == nil and last_app().label == nil, "tap ended: off, no second note")
_norns.input_ended()
check(_menu.input == "off", "ended again: still off")
_norns.input_chosen("mic", "", "")
check(_menu.input == "mic" and #links == 2, "menu: back to the mac's input")
_norns.input_chosen("app", "", "")
check(_menu.input == "off", "an app without a bundle id: off")

-- the old switch still works
_menu.set_mic(false)
check(_menu.input == "off" and #links == 0, "set_mic(false)")
_menu.set_mic(true)
check(_menu.input == "mic" and #links == 2, "set_mic(true)")

-- the next start after SYS: SYS again, and said so
_menu.next_input()
check(_menu.input == "system" and exists(kept), "SYS is kept")
setup(true)
_menu.check_mic()
check(_menu.input == "system" and #links == 0 and last_app().target == "system" and last_app().label ~= nil,
  "starts with SYS, with a note")
check(calls.monitor == false, "and the monitor to TAPE only, also after a restart")
_menu.check_mic()
check(#calls.app == 1, "checked once")
audio.routing_default()
check(calls.capture == 0, "SYS never opens capture, even on a routing reset")
-- after an app: that app
_norns.input_chosen("app", "com.google.Chrome", "Google Chrome")
setup(true)
_menu.check_mic()
check(_menu.input == "app" and last_app().target == "com.google.Chrome" and last_app().label == "Google Chrome",
  "starts with the app")
audio.routing_default()
check(calls.capture == 0, "APP never opens capture")
-- after OFF: off, quietly, nothing kept for an app
_menu.next_input()
check(_menu.input == "off" and not exists(kept), "OFF forgets the app")
setup(true)
check(exists(mic_off), "kept off")
_menu.check_mic()
check(_menu.input == "off" and #links == 0 and last_app().label == nil and last_shown() == 0, "starts off, no note")
audio.routing_default()
check(calls.capture == 0, "OFF never opens capture")
-- after MIC: the explicit choice survives restart with a mono input
_menu.next_input()
check(exists(kept) and not exists(mic_off), "MIC is remembered")
setup(true, true)
_menu.check_mic()
check(_menu.input == "mic" and #links == 2, "saved MIC restores both channels")
audio.routing_default()
check(#links == 2 and links[1][1] == "system:capture_1" and links[2][1] == "system:capture_1"
  and links[2][2] == "crone:input_2", "mono still feeds both sides after a reset")
table.insert(links, {"auv3:out_1", "crone:input_1"})
_menu.set_mic(false)
check(#links == 1 and links[1][1] == "auv3:out_1", "switching off leaves other clients alone")
_menu.set_mic(true)

-- no app tapping here: MIC > OFF > MIC
os.remove(mic_off)
setup(false)
_menu.check_mic()
_menu.next_input()
check(_menu.input == "off", "without app input MIC > OFF")
_menu.next_input()
check(_menu.input == "mic", "OFF > MIC")
_norns.input_chosen("system", "", "")
check(_menu.input == "off", "all apps without app input: off")

local f = assert(io.open(kept, "w"))
f:write("bad mode\n")
f:close()
setup(true)
_menu.check_mic()
check(calls.capture == 0 and _menu.input == "off", "corrupt mode falls back to off")
_norns.show_control = nil
audio = dofile("lua/core/audio.lua")
audio.system_connect()
check(calls.capture == 2, "hardware retains default system capture")
os.remove(mic_off)
os.remove(kept)
print(fails == 0 and "input modes: all scenarios pass" or (fails .. " failures"))
os.exit(fails == 0)
