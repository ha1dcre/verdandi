local textentry= require 'textentry'
local util = require 'util'

local STARTUP_SOUND = "STARTUP SOUND"

local m = {
  pos = 1,
  list = {"RESET", "PASSWORD >", "DISPLAY >", "BATTERY WARNING", STARTUP_SOUND},
  pages = {"RESET", "PASSWORD", "DISPLAY"}
}

if os.getenv("NORNS_PLATFORM") ~= nil then
  m.list = {STARTUP_SOUND, "RESET"}
  m.pages = {[2] = "RESET"}
end

local function startup_sound_enabled()
  return not util.file_exists(_path.startup_sound_off)
end

local function set_startup_sound(enabled)
  if enabled == startup_sound_enabled() then return end
  if enabled then
    local ok, err = os.remove(_path.startup_sound_off)
    if not ok then print("startup sound: " .. err) end
  else
    local f, err = io.open(_path.startup_sound_off, "w")
    if f then f:close() else print("startup sound: " .. err) end
  end
  _menu.redraw()
end

m.key = function(n,z)
  if n==2 and z==1 then
    _menu.set_page("SYSTEM")
  elseif n==3 and z==1 then
    if m.pages[m.pos]=="RESET" then
      _menu.set_page("RESET")
    elseif m.pages[m.pos]=="PASSWORD" then
      textentry.enter(m.passdone, "", "new password:", m.passcheck)
    elseif m.pages[m.pos]=="DISPLAY" then
      _menu.set_page("DISPLAY")
    elseif m.list[m.pos] == STARTUP_SOUND then
      set_startup_sound(not startup_sound_enabled())
    end
  end
end

m.enc = function(n,delta)
  if n==2 then
    m.pos = util.clamp(m.pos + delta, 1, #m.list)
    _menu.redraw()
  elseif n==3 and m.list[m.pos]=="BATTERY WARNING" then
    norns.state.battery_warning = (delta>0) and 1 or 0
    screen.update = screen.update_default
    _menu.redraw()
  elseif n == 3 and delta ~= 0 and m.list[m.pos] == STARTUP_SOUND then
    set_startup_sound(delta > 0)
  end
end

m.redraw = function()
  screen.clear()
  for i=1,6 do
    if (i > 3 - m.pos) and (i < #m.list - m.pos + 4) then
      screen.move(0,10*i)
      local line = m.list[i+m.pos-3]
      if(i==3) then
        screen.level(15)
      else
        screen.level(4)
      end
      screen.text(line)
      if line == "BATTERY WARNING" or line == STARTUP_SOUND then
        local enabled
        if line == STARTUP_SOUND then enabled = startup_sound_enabled()
        else enabled = norns.state.battery_warning == 1 end
        screen.move(128, 10*i)
        screen.text_right(enabled and "on" or "off")
      end
    end
  end
  screen.update()
end

m.init = norns.none
m.deinit = norns.none

m.passcheck = function(txt)
  if txt ~= nil then
    if string.len(txt) < 8 then
      return ("remaining: "..8 - string.len(txt))
    elseif string.len(txt) > 63 then
      return ("too long")
    end
  end
end

m.passdone = function(txt)
  if txt ~= nil then
    if string.len(txt) >= 8 and string.len(txt) < 64 then
      local q = txt:gsub("'", "'\\''")
      norns.system_cmd("printf '%s\\n' 'we:"..q.."' | sudo chpasswd && echo __ok__", function(out)
        if out:match("__ok__") then print("ssh password changed")
        else print("!! ssh password change failed !!") end
      end)
      norns.system_cmd("printf '%s\\n' '"..q.."' '"..q.."' | sudo smbpasswd -a we && echo __ok__", function(out)
        if out:match("__ok__") then print("samba password changed")
        else print("!! samba password change failed !!") end
      end)
      local hotspotpasswd_status;
      local fd = io.open("home/we/norns/.system.hotspot_password", "w+")
      if fd then
        io.output(fd)
        io.write(txt)
        io.close(fd)
        hotspotpasswd_status = true
      end
      if hotspotpasswd_status then print("hotspot password changed, toggle WIFI off/on to take effect") end
    elseif string.len(txt) <= 8 then
      print("!! password must be at least 8 characters !!")
      print("!! password has not been changed !!")
    elseif string.len(txt) > 64 then
      print("!! password cannot be longer than 63 characters !!")
      print("!! password has not been changed !!")
    end
  end
  _menu.set_page("SETTINGS")
end

return m
