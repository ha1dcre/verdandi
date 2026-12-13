-- Run from the repo root with Lua 5.3. Simulate timer expiry without a 15 minute wait.
local function test(platform)
  local timer = {start = function(self) self.armed = true end}
  package.loaded["core/metro"] = {[36] = timer}
  local frames, clears = 0, 0
  local function noop() end
  _norns = {
    screen_brightness = noop, screen_contrast = noop, screen_gamma = noop,
    screen_update = function() frames = frames + 1 end,
    screen_clear = function() clears = clears + 1 end,
  }
  _path = {display_settings = "/nonexistent/display.lua"}
  local getenv = os.getenv
  os.getenv = function(k) if k == "NORNS_PLATFORM" then return platform end return getenv(k) end
  local screen = dofile("lua/core/screen.lua")
  os.getenv = getenv
  screen.update()
  screen.ping()
  if timer.armed then timer:event() end
  screen.update()
  if platform == "macos" then
    assert(not timer.armed and clears == 0 and frames == 2, "idle Mac display must keep updating")
    screen.sleep()
  else
    assert(timer.armed and timer.time == 900 and timer.count == 1, "hardware timer")
    assert(clears == 1 and frames == 2, "hardware blanking")
  end
  local before = frames
  screen.update()
  assert(frames == before, "sleep suppresses updates")
  screen.ping()
  screen.update()
  assert(frames == before + 1, "wake restores updates")
end
test("macos")
test(nil)
print("screen idle: all scenarios pass")
