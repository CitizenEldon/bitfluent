-- prompt_revision front end for Hammerspoon (SPEC §6).
-- ⌃⌥⌘R rewrites the selected text for the model it's going to; ⌃⌥⌘Z puts the last original back;
-- ⌃⌥⌘V pastes the last rewrite (for when focus changed before it arrived). Never presses Enter.

local M = {}

local HOME = os.getenv("HOME")
local REPO = HOME .. "/Developer/prompt_revision"
local SUPPORT = HOME .. "/Library/Application Support/prompt-revision"

M.config = {
  hotkeys = {
    rewrite = { { "ctrl", "alt", "cmd" }, "R" },
    restore = { { "ctrl", "alt", "cmd" }, "Z" },
    pasteLast = { { "ctrl", "alt", "cmd" }, "V" },
  },
  copyTimeout = 0.3, -- seconds to wait for ⌘C to land on the pasteboard
  requestTimeout = 95, -- the service gives up on the model at 90 s
  contextChars = 6000,
  axBudget = 0.8, -- seconds allowed for reading context from Accessibility
  axMaxNodes = 6000,
  ocrHelper = REPO .. "/bin/prompt-revision-ocr",
  ocrTimeout = 4,
}

local electronApps = {
  ["com.anthropic.claudefordesktop"] = true,
  ["com.openai.codex"] = true,
  ["com.google.antigravity"] = true,
}
local chatApps = {
  ["com.anthropic.claudefordesktop"] = true,
  ["com.openai.codex"] = true,
  ["com.openai.chat"] = true,
  ["com.google.antigravity"] = true,
}
local browsers = {
  ["com.apple.Safari"] = "safari",
  ["com.google.Chrome"] = "chromium",
  ["com.brave.Browser"] = "chromium",
  ["com.microsoft.edgemac"] = "chromium",
  ["com.vivaldi.Vivaldi"] = "chromium",
  ["company.thebrowser.Browser"] = "chromium", -- Arc
  ["org.mozilla.firefox"] = "firefox",
}
local terminals = {
  ["com.apple.Terminal"] = "terminal",
  ["com.googlecode.iterm2"] = "iterm",
  ["com.mitchellh.ghostty"] = "other",
  ["dev.warp.Warp-Stable"] = "other",
  ["net.kovidgoyal.kitty"] = "other",
  ["com.github.wez.wezterm"] = "other",
}
local agentNames = { claude = true, codex = true, agy = true, gemini = true }

-- Words that appear in model pickers (SPEC §2). Matched as whole words.
local pickerWords = {
  "Opus", "Sonnet", "Haiku", "Fable", "Mythos",
  "GPT%-6[%.%d]*", "Luna", "Terra", "Sol", "Astra", "Instant",
  "Hydrogen", "Argon", "Neon", "Carbon", "Flash",
}

local log = hs.logger.new("promptrev", "info")
local state = { busy = false, lastOriginal = nil, lastRewrite = nil, lastTarget = nil, seq = 0 }

---------------------------------------------------------------------------
-- Service
---------------------------------------------------------------------------

local function readFile(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function servicePort()
  local port
  for _, path in ipairs({ SUPPORT .. "/config.toml", REPO .. "/config.toml" }) do
    local s = readFile(path)
    if s then
      local section = s:match("%[service%](.-)\n%[") or s:match("%[service%](.*)$") or ""
      port = port or section:match("port%s*=%s*(%d+)")
    end
  end
  return port or "47613"
end

local function request(method, path, body, callback)
  local token = (readFile(SUPPORT .. "/token") or ""):gsub("%s+", "")
  if token == "" then
    callback(nil, "the prompt-revision service isn't installed (no token)")
    return
  end
  local url = "http://127.0.0.1:" .. servicePort() .. path
  local headers = { ["Authorization"] = "Bearer " .. token, ["Content-Type"] = "application/json" }
  local done = function(status, data)
    if status == 200 then
      local ok, decoded = pcall(hs.json.decode, data)
      if ok and decoded then return callback(decoded, nil) end
      return callback(nil, "bad response from the service")
    elseif status <= 0 then
      return callback(nil, "the prompt-revision service isn't running")
    end
    return callback(nil, "service error " .. tostring(status))
  end
  if method == "GET" then
    hs.http.asyncGet(url, headers, done)
  else
    hs.http.asyncPost(url, hs.json.encode(body or {}), headers, done)
  end
end

---------------------------------------------------------------------------
-- Indicator: a small pill above the text box
---------------------------------------------------------------------------

local pill, pillTimer, tickTimer

local function hidePill()
  if tickTimer then tickTimer:stop(); tickTimer = nil end
  if pillTimer then pillTimer:stop(); pillTimer = nil end
  if pill then pill:delete(0.25); pill = nil end
end

local function anchorFrame(elem)
  local ok, frame = pcall(function() return elem and elem:attributeValue("AXFrame") end)
  if ok and frame and frame.w and frame.w > 0 then return frame end
  local win = hs.window.focusedWindow()
  if win then return win:frame() end
  return hs.screen.mainScreen():frame()
end

-- kind: "busy" | "done" | "error" | "info"
local function showPill(text, kind, anchor, duration)
  -- Any final state (done, error, info) ends the busy pill's once-a-second redraw; otherwise
  -- the redraw brings "Rewriting…" back and cancels the timer that hides the final pill.
  if kind ~= "busy" and tickTimer then tickTimer:stop(); tickTimer = nil end
  local colors = {
    busy = { red = 0.12, green = 0.12, blue = 0.14, alpha = 0.92 },
    done = { red = 0.10, green = 0.42, blue = 0.22, alpha = 0.94 },
    error = { red = 0.62, green = 0.16, blue = 0.14, alpha = 0.95 },
    info = { red = 0.20, green = 0.20, blue = 0.24, alpha = 0.94 },
  }
  local styled = hs.styledtext.new(text, {
    font = { name = ".AppleSystemUIFont", size = 13 },
    color = { white = 1, alpha = 1 },
  })
  local size = hs.drawing.getTextDrawingSize(styled)
  local w, h = math.min(size.w + 28, 640), 30
  local f = anchor or anchorFrame(nil)
  local screen = hs.screen.mainScreen():frame()
  local x = math.max(screen.x + 8, math.min(f.x + (f.w - w) / 2, screen.x + screen.w - w - 8))
  local y = f.y - h - 8
  if y < screen.y + 4 then y = f.y + 8 end
  if pill then pill:delete(); pill = nil end
  if pillTimer then pillTimer:stop(); pillTimer = nil end
  pill = hs.canvas.new({ x = x, y = y, w = w, h = h })
  pill:level(hs.canvas.windowLevels.overlay)
  pill:behavior({ "canJoinAllSpaces", "transient" })
  pill:appendElements(
    { type = "rectangle", action = "fill", roundedRectRadii = { xRadius = 15, yRadius = 15 }, fillColor = colors[kind] or colors.info },
    { type = "text", text = styled, frame = { x = 14, y = 6, w = w - 20, h = h - 8 } }
  )
  pill:show(0.1)
  if duration then pillTimer = hs.timer.doAfter(duration, hidePill) end
end

local function startBusy(label, anchor)
  local started = hs.timer.secondsSinceEpoch()
  if tickTimer then tickTimer:stop() end
  local function render()
    if not state.busy then -- the request finished or timed out: never redraw a stale busy pill
      if tickTimer then tickTimer:stop(); tickTimer = nil end
      return
    end
    local secs = math.floor(hs.timer.secondsSinceEpoch() - started)
    local suffix = secs >= 2 and string.format(" %ds", secs) or ""
    showPill(label .. "…" .. suffix, "busy", anchor)
  end
  render()
  tickTimer = hs.timer.doEvery(1, render)
end

---------------------------------------------------------------------------
-- Pasteboard
---------------------------------------------------------------------------

local function savePasteboard()
  return { data = hs.pasteboard.readAllData(), text = hs.pasteboard.getContents() }
end

local function restorePasteboard(saved)
  if not saved then return end
  if saved.data and next(saved.data) then
    hs.pasteboard.writeAllData(saved.data)
  elseif saved.text then
    hs.pasteboard.setContents(saved.text)
  else
    hs.pasteboard.clearContents()
  end
end

-- The hotkey fires while ⌃⌥⌘ are still held; a synthetic ⌘C or ⌘V sent then would carry them.
local function afterModifiersReleased(fn, timeout)
  local waited = 0
  local timer
  local function free()
    local m = hs.eventtap.checkKeyboardModifiers()
    return not (m.ctrl or m.alt or m.cmd or m.shift)
  end
  if free() then return fn() end
  timer = hs.timer.doEvery(0.02, function()
    waited = waited + 0.02
    if free() or waited >= (timeout or 1.5) then
      timer:stop()
      fn()
    end
  end)
end

-- Copy the selection with ⌘C; calls back with the text or nil. Restores the user's pasteboard.
local function copySelectionNow(callback)
  local saved = savePasteboard()
  local before = hs.pasteboard.changeCount()
  hs.eventtap.keyStroke({ "cmd" }, "c", 0)
  local waited, step = 0, 0.01
  local timer
  timer = hs.timer.doEvery(step, function()
    waited = waited + step
    if hs.pasteboard.changeCount() ~= before then
      timer:stop()
      local text = hs.pasteboard.getContents()
      restorePasteboard(saved)
      callback(text)
    elseif waited >= M.config.copyTimeout then
      timer:stop()
      callback(nil)
    end
  end)
end

local function pasteText(text, after)
  afterModifiersReleased(function()
    local saved = savePasteboard()
    hs.pasteboard.setContents(text)
    hs.timer.doAfter(0.03, function()
      hs.eventtap.keyStroke({ "cmd" }, "v", 0)
      hs.timer.doAfter(0.35, function()
        restorePasteboard(saved)
        if after then after() end
      end)
    end)
  end)
end

---------------------------------------------------------------------------
-- Accessibility helpers
---------------------------------------------------------------------------

local function ax(elem, attr)
  local ok, v = pcall(function() return elem:attributeValue(attr) end)
  if ok then return v end
  return nil
end

local function sameElement(a, b)
  if a == nil or b == nil then return a == b end
  local ok, eq = pcall(function() return a == b end)
  if ok and eq then return true end
  local fa, fb = ax(a, "AXFrame"), ax(b, "AXFrame")
  return ax(a, "AXRole") == ax(b, "AXRole") and fa and fb and fa.x == fb.x and fa.y == fb.y
end

local function focusedElement()
  local sys = hs.axuielement.systemWideElement()
  return ax(sys, "AXFocusedUIElement")
end

function M.enableElectronAX(app)
  if not app then return end
  local bid = app:bundleID()
  if bid and electronApps[bid] then
    local el = hs.axuielement.applicationElement(app)
    if el then pcall(function() el:setAttributeValue("AXManualAccessibility", true) end) end
  end
end

local function pickerMatch(text)
  if not text or text == "" or #text > 60 then return nil end
  for _, word in ipairs(pickerWords) do
    if text:find("%f[%w]" .. word .. "%f[%W]") then return text end
  end
  return nil
end

-- Walk the window's AX tree from the end (most recent messages first), collecting text
-- outside the composer, and the model picker's label if one is visible.
local function readAXContext(win, composer)
  local root = win and hs.axuielement.windowElement(win)
  if not root then return { text = "", nodes = 0, label = nil } end
  local chunks, total, nodes, label = {}, 0, 0, nil
  local deadline = hs.timer.secondsSinceEpoch() + M.config.axBudget
  local skipRoles = { AXScrollBar = true, AXMenuBar = true, AXToolbar = true }

  local function visit(el, depth)
    if nodes >= M.config.axMaxNodes or total >= M.config.contextChars then return end
    if hs.timer.secondsSinceEpoch() > deadline then return end
    nodes = nodes + 1
    if composer and sameElement(el, composer) then return end
    local role = ax(el, "AXRole") or ""
    if skipRoles[role] then return end
    if role == "AXButton" or role == "AXPopUpButton" or role == "AXMenuButton" then
      if not label then
        label = pickerMatch(ax(el, "AXTitle")) or pickerMatch(ax(el, "AXDescription")) or pickerMatch(ax(el, "AXValue"))
        if not label then
          for _, c in ipairs(ax(el, "AXChildren") or {}) do
            label = label or pickerMatch(ax(c, "AXValue")) or pickerMatch(ax(c, "AXTitle"))
          end
        end
      end
      return -- button text isn't conversation
    end
    if role == "AXStaticText" or role == "AXHeading" then
      local v = ax(el, "AXValue") or ax(el, "AXTitle") or ax(el, "AXDescription")
      if type(v) == "string" and v:match("%S") then
        table.insert(chunks, v)
        total = total + #v + 1
      end
      if role == "AXStaticText" then return end
    end
    if depth > 60 then return end
    local kids = ax(el, "AXChildren") or {}
    for i = #kids, 1, -1 do
      visit(kids[i], depth + 1)
      if total >= M.config.contextChars then return end
    end
  end

  visit(root, 0)
  -- chunks were collected newest-first; put them back in reading order
  local ordered = {}
  for i = #chunks, 1, -1 do table.insert(ordered, chunks[i]) end
  local text = table.concat(ordered, "\n")
  if #text > M.config.contextChars then text = text:sub(-M.config.contextChars) end
  return { text = text, nodes = nodes, label = label }
end

-- Is the chat app in its coding-agent mode? (ChatGPT's Codex mode, Claude's Code tab.)
local function detectMode(win, bid)
  local root = win and hs.axuielement.windowElement(win)
  if not root then return "" end
  local n, mode = 0, ""
  local deadline = hs.timer.secondsSinceEpoch() + 0.3
  local function visit(el, depth)
    if mode ~= "" or n > 600 or depth > 40 or hs.timer.secondsSinceEpoch() > deadline then return end
    n = n + 1
    if ax(el, "AXRole") == "AXPopUpButton" then
      local t = (ax(el, "AXTitle") or ax(el, "AXDescription") or ""):lower()
      if bid == "com.openai.codex" and t:find("current mode: codex", 1, true) then mode = "codex" end
      if bid == "com.anthropic.claudefordesktop" and (t:find("permissions", 1, true) or t:find("accept edits", 1, true) or t:find("plan mode", 1, true)) then
        mode = "code"
      end
      return
    end
    for _, c in ipairs(ax(el, "AXChildren") or {}) do visit(c, depth + 1) end
  end
  visit(root, 0)
  return mode
end

local function ocrContext(app, callback)
  local helper = M.config.ocrHelper
  if not hs.fs.attributes(helper) then return callback("") end
  local finished = false
  local task
  task = hs.task.new(helper, function(code, out, err)
    if finished then return end
    finished = true
    if code ~= 0 then log.w("OCR helper exit " .. tostring(code) .. ": " .. tostring(err)) end
    callback(code == 0 and (out or "") or "")
  end, { "--pid", tostring(app:pid()), "--exclude-bottom", "0.18", "--max-chars", tostring(M.config.contextChars) })
  task:start()
  hs.timer.doAfter(M.config.ocrTimeout, function()
    if not finished then
      finished = true
      pcall(function() task:terminate() end)
      callback("")
    end
  end)
end

---------------------------------------------------------------------------
-- Target detection
---------------------------------------------------------------------------

local function applescript(src)
  local ok, result = hs.osascript.applescript(src)
  if ok then return result end
  return nil
end

local function browserURL(app, kind)
  local name = app:name()
  if kind == "safari" then
    return applescript('tell application "' .. name .. '" to return URL of front document')
  elseif kind == "chromium" then
    return applescript('tell application "' .. name .. '" to return URL of active tab of front window')
  elseif kind == "firefox" then
    -- Firefox has no AppleScript URL; read the address bar through Accessibility.
    local win = app:focusedWindow()
    local root = win and hs.axuielement.windowElement(win)
    local found
    local count = 0
    local function visit(el, depth)
      if found or count > 400 or depth > 12 then return end
      count = count + 1
      local role = ax(el, "AXRole")
      if role == "AXTextField" or role == "AXComboBox" then
        local v = ax(el, "AXValue")
        if type(v) == "string" and v:match("^%S+%.%a%a+") then found = v; return end
      end
      for _, c in ipairs(ax(el, "AXChildren") or {}) do visit(c, depth + 1) end
    end
    if root then visit(root, 0) end
    if found then return found end
    local title = (win and win:title() or ""):lower()
    if title:find("claude") then return "https://claude.ai/" end
    if title:find("chatgpt") then return "https://chatgpt.com/" end
    if title:find("gemini") then return "https://gemini.google.com/" end
    return nil
  end
end

local function agentOnTTY(tty)
  if not tty or tty == "" then return nil end
  local out = hs.execute("/bin/ps -t " .. tty:gsub("^/dev/", "") .. " -o comm=")
  for line in (out or ""):gmatch("[^\n]+") do
    local name = line:match("([^/%s]+)%s*$")
    if name and agentNames[name] then return name end
  end
  return nil
end

local function terminalAgent(app, kind)
  local tty
  if kind == "terminal" then
    tty = applescript('tell application "Terminal" to return tty of selected tab of front window')
  elseif kind == "iterm" then
    tty = applescript('tell application "iTerm2" to return tty of current session of current window')
  end
  local agent = agentOnTTY(tty)
  if agent then return agent end
  -- No per-tab TTY (Ghostty and others): look at the window title, then at the app's children.
  local title = (app:focusedWindow() and app:focusedWindow():title() or ""):lower()
  for name in pairs(agentNames) do
    if title:find(name, 1, true) then return name end
  end
  local out = hs.execute("/bin/ps -A -o ppid=,pid=,comm=")
  local children, names = {}, {}
  for ppid, pid, comm in (out or ""):gmatch("%s*(%d+)%s+(%d+)%s+([^\n]+)") do
    children[ppid] = children[ppid] or {}
    table.insert(children[ppid], pid)
    names[pid] = comm:match("([^/]+)%s*$")
  end
  local seen = {}
  local function walk(pid, depth)
    if depth > 6 then return end
    for _, child in ipairs(children[pid] or {}) do
      local n = names[child]
      if n and agentNames[n] then seen[n] = true end
      walk(child, depth + 1)
    end
  end
  walk(tostring(app:pid()), 0)
  local only, count = nil, 0
  for n in pairs(seen) do only = n; count = count + 1 end
  if count == 1 then return only end
  return nil
end

local function detectSurface(app)
  local bid = app:bundleID() or ""
  local surface = { bundle_id = bid, app_name = app:name() or "", url = "", terminal_process = "", app_mode = "" }
  if chatApps[bid] then
    surface.app_mode = detectMode(app:focusedWindow() or app:mainWindow(), bid)
  elseif browsers[bid] then
    surface.url = browserURL(app, browsers[bid]) or ""
  elseif terminals[bid] then
    surface.terminal_process = terminalAgent(app, terminals[bid]) or ""
  end
  return surface
end

---------------------------------------------------------------------------
-- Main actions
---------------------------------------------------------------------------

local function finishBusy() state.busy = false end

function M.rewrite()
  if state.busy then
    showPill("Already rewriting…", "info", nil, 1.5)
    return
  end
  local app = hs.application.frontmostApplication()
  if not app then return end
  local win = app:focusedWindow()
  local composer = focusedElement()
  local anchor = anchorFrame(composer)
  state.busy = true
  state.seq = state.seq + 1
  local seq = state.seq

  local function captured(text)
    if not text or not text:match("%S") then
      finishBusy()
      showPill("Select text first", "error", anchor, 2)
      return
    end
    startBusy("Rewriting", anchor)
    local surface = detectSurface(app)
    local isTerminal = terminals[surface.bundle_id] ~= nil

    local function send(context, label)
      local body = { text = text, surface = surface, model_label = label or "", context = context or "" }
      request("POST", "/v1/target", body, function(res)
        if res and res.ok and state.busy and state.seq == seq then
          startBusy("Rewriting for " .. res.target.model, anchor)
        end
      end)
      local timedOut = false
      local guard = hs.timer.doAfter(M.config.requestTimeout, function()
        timedOut = true
        finishBusy()
        showPill("Timed out; your text is unchanged", "error", anchor, 4)
      end)
      request("POST", "/v1/rewrite", body, function(res, err)
        guard:stop()
        if timedOut or state.seq ~= seq then return end
        finishBusy()
        if err or not res then
          showPill(err or "No response", "error", anchor, 4)
          return
        end
        if not res.ok then
          showPill((res.error or "Rewrite failed") .. "; your text is unchanged", "error", anchor, 4)
          return
        end
        state.lastOriginal, state.lastRewrite, state.lastTarget = text, res.rewrite, res.target
        state.lastApp, state.lastTerminal = surface.bundle_id, isTerminal
        local front = hs.application.frontmostApplication()
        if not front or front:bundleID() ~= app:bundleID() or not sameElement(focusedElement(), composer) then
          showPill("Focus changed; press ⌃⌥⌘V to paste the rewrite", "info", nil, 5)
          return
        end
        local secs = string.format("%.1f s", (res.latency_ms or 0) / 1000)
        if isTerminal then
          if not text:find("\n") then
            -- A selection can't be pasted over in a terminal agent: clear the input line first.
            hs.eventtap.keyStroke({ "ctrl" }, "e", 0)
            hs.eventtap.keyStroke({ "ctrl" }, "u", 0)
            pasteText(res.rewrite)
            showPill("Rewritten for " .. res.target.model .. " · " .. secs, "done", anchor, 1.6)
          else
            hs.pasteboard.setContents(res.rewrite)
            showPill("Rewrite copied: clear the input, then ⌘V", "info", anchor, 5)
          end
          return
        end
        pasteText(res.rewrite)
        showPill("Rewritten for " .. res.target.model .. " · " .. secs, "done", anchor, 1.6)
      end)
    end

    if isTerminal then
      send("", nil) -- terminal scrollback is noisy; send no context
      return
    end
    M.enableElectronAX(app)
    local ctx = readAXContext(win, composer)
    log.i(string.format("AX context: %d nodes, %d chars, label=%s", ctx.nodes, #ctx.text, tostring(ctx.label)))
    if ctx.nodes < 15 and chatApps[surface.bundle_id] or (ctx.nodes < 15 and browsers[surface.bundle_id]) then
      ocrContext(app, function(ocr)
        if state.seq ~= seq or not state.busy then return end
        send(ocr, ctx.label)
      end)
    else
      send(ctx.text, ctx.label)
    end
  end

  -- Read the selection through Accessibility (instant, leaves the pasteboard alone);
  -- fall back to ⌘C once the hotkey's modifiers are released.
  local selected = composer and ax(composer, "AXSelectedText")
  if type(selected) == "string" and selected:match("%S") then
    captured(selected)
  else
    afterModifiersReleased(function() copySelectionNow(captured) end)
  end
end

function M.restore()
  local function put(original, terminal)
    if not original then
      showPill("Nothing to restore", "info", nil, 1.5)
      return
    end
    local app = hs.application.frontmostApplication()
    local bid = app and app:bundleID() or ""
    if terminal or terminals[bid] then
      hs.pasteboard.setContents(original)
      showPill("Original copied: clear the input, then ⌘V", "info", nil, 4)
      return
    end
    afterModifiersReleased(function()
      hs.eventtap.keyStroke({ "cmd" }, "a", 0) -- select the text box's contents
      pasteText(original)
    end)
    showPill("Original restored", "done", anchorFrame(focusedElement()), 1.4)
  end
  if state.lastOriginal then return put(state.lastOriginal, state.lastTerminal) end
  request("GET", "/v1/history?n=1", nil, function(res)
    local e = res and res.entries and res.entries[1]
    put(e and e.original or nil, false)
  end)
end

function M.pasteLast()
  if not state.lastRewrite then
    showPill("No rewrite to paste", "info", nil, 1.5)
    return
  end
  pasteText(state.lastRewrite)
  showPill("Pasted the last rewrite", "done", anchorFrame(focusedElement()), 1.4)
end

-- For testing from the `hs` command line: what would be sent for the front app.
function M.debugContext()
  local app = hs.application.frontmostApplication()
  M.enableElectronAX(app)
  local surface = detectSurface(app)
  local ctx = readAXContext(app:focusedWindow(), focusedElement())
  return hs.json.encode({ surface = surface, nodes = ctx.nodes, label = ctx.label, chars = #ctx.text, tail = ctx.text:sub(-400) }, true)
end

-- For testing: is a pill showing, and is the busy redraw still running?
function M.status()
  return hs.json.encode({ busy = state.busy, pill = pill ~= nil, ticking = tickTimer ~= nil, hideScheduled = pillTimer ~= nil })
end

-- For testing: context statistics for an app's main window, without returning its text.
function M.inspect(bundleID)
  local app = hs.application.get(bundleID)
  if not app then return "not running" end
  M.enableElectronAX(app)
  local t0 = hs.timer.secondsSinceEpoch()
  local ctx = readAXContext(app:mainWindow(), nil)
  return hs.json.encode({
    nodes = ctx.nodes, chars = #ctx.text, label = ctx.label,
    ms = math.floor((hs.timer.secondsSinceEpoch() - t0) * 1000),
    lines = select(2, ctx.text:gsub("\n", "")) + 1,
  })
end

function M.inspectSurface(bundleID)
  local app = hs.application.get(bundleID)
  if not app then return "not running" end
  return hs.json.encode(detectSurface(app))
end

function M.start()
  local hk = M.config.hotkeys
  M.hotkeys = {
    hs.hotkey.bind(hk.rewrite[1], hk.rewrite[2], M.rewrite),
    hs.hotkey.bind(hk.restore[1], hk.restore[2], M.restore),
    hs.hotkey.bind(hk.pasteLast[1], hk.pasteLast[2], M.pasteLast),
  }
  for bid in pairs(electronApps) do
    for _, app in ipairs(hs.application.applicationsForBundleID(bid)) do M.enableElectronAX(app) end
  end
  M.watcher = hs.application.watcher.new(function(_, event, app)
    if event == hs.application.watcher.launched or event == hs.application.watcher.activated then
      M.enableElectronAX(app)
    end
  end)
  M.watcher:start()
  log.i("prompt_revision loaded; service port " .. servicePort())
  return M
end

return M
