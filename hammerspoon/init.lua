-- prompt_revision hotkeys (source: ~/Developer/prompt_revision/hammerspoon/prompt_revision.lua)
require("hs.ipc")
hs.autoLaunch(true) -- start Hammerspoon at login so the hotkeys are always there
package.path = os.getenv("HOME") .. "/Developer/prompt_revision/hammerspoon/?.lua;" .. package.path
PromptRevision = require("prompt_revision").start()
