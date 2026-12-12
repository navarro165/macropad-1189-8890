-- Hammerspoon example: reset the macropad a few seconds after the Mac wakes from sleep.
-- After a sleep the knob has been seen sending wrong-direction clicks until the keypad was
-- replugged; `macropad reset` re-enumerates it the same way without touching the cable.
--
-- Install: copy this file to ~/.hammerspoon/macropad-wake.lua, set `tool` below to where
-- you built the macropad binary, add `require("macropad-wake")` to ~/.hammerspoon/init.lua,
-- and reload Hammerspoon. Each wake prints a "macropad-wake (systemDidWake): exit 0 ..."
-- line to the Hammerspoon console.
local M = {}
local tool = os.getenv("HOME") .. "/macropad-1189-8890/macropad"  -- edit to your path

function M.reset(reason)
  hs.timer.doAfter(3, function()
    hs.task.new(tool, function(code, out, err)
      print(string.format("macropad-wake (%s): exit %d %s%s", reason, code, out or "", err or ""))
    end, { "reset" }):start()
  end)
end

M.watcher = hs.caffeinate.watcher.new(function(event)
  if event == hs.caffeinate.watcher.systemDidWake then M.reset("systemDidWake") end
end)
M.watcher:start()

return M
