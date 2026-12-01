-- bitfluent hotkeys (source: ~/Developer/bitfluent/hammerspoon/bitfluent.lua)
require("hs.ipc")
hs.autoLaunch(true) -- start Hammerspoon at login so the hotkeys are always there
package.path = os.getenv("HOME") .. "/Developer/bitfluent/hammerspoon/?.lua;" .. package.path
Bitfluent = require("bitfluent").start()
