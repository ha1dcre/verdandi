-- Run from the repo root with Lua 5.3. Test the actual menus and MIDI routing
-- with a simulated macOS device, then load the module again as on hardware.
package.path = "lua/?.lua;lua/core/?.lua;lua/lib/?.lua;" .. package.path
tab = require 'tabutil'
util = require 'util'
package.loaded['core/keyboard'] = {keymap = {}}
grid, arc, hid = {devices = {}}, {devices = {}}, {devices = {}}
local lines, sent, clock_label = {}, {}, {}
local function noop() end
screen = {clear = function() lines = {} end, move = noop, level = noop, update = noop,
  text = function(s) lines[s] = true end}
_menu = {redraw = noop, rebuild_params = noop}
params = {lookup = {clock_midi_out_1 = true}, lookup_param = function() return clock_label end,
  show = noop, hide = noop, set = noop}
_norns = {midi = {}, midi_send = function(device, data) sent = {device, data} end}

local function load_midi(platform)
  local getenv = os.getenv
  os.getenv = function(k) if k == "NORNS_PLATFORM" then return platform end return getenv(k) end
  midi = dofile('lua/core/midi.lua')
  os.getenv = getenv
end

load_midi("macos")
local menu = require 'core/menu/devices'
local handle = {}
_norns.midi.add(1, "virtual", handle)
assert(midi.devices[1].name == "virtual" and midi.connect(1).name == "none")
-- A saved slot from an older version connects without any migration.
midi.vports[1].name = "virtual"
midi.update_devices()
assert(midi.connect(1).connected and clock_label.name == "1. Verdandi")
assert(midi.display_name("virtual", 6) == "Verdandi")
assert(midi.display_name("Verdandi AUv3") == "Verdandi AUv3")
assert(midi.display_name("Verdandi keys") == "Verdandi keys")
assert(midi.display_name("Other Keyboard", 6) == "OK")

menu.init()
menu.key(3, 1)
menu.redraw()
assert(lines["1. Verdandi"] and not lines["1. virtual"])
menu.enc(2, 1)
menu.key(3, 1)
menu.enc(2, 1)
menu.redraw()
assert(lines["Verdandi"] and not lines["virtual"])
menu.key(3, 1)
assert(midi.connect(1).name == "none" and midi.connect(2).name == "virtual")
midi.connect(2):note_on(54, 82, 9)
assert(sent[1] == handle and table.concat(sent[2], ",") == "152,54,82")
_norns.midi.remove(1)
assert(not midi.connect(2).connected)
_norns.midi.add(3, "virtual", {})
assert(midi.connect(2).connected and midi.connect(2).name == "virtual")
load_midi(nil)
assert(midi.display_name("virtual") == "virtual")
print("MIDI port names, menus, saved routing and reconnect passed")
