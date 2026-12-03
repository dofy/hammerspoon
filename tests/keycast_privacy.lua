-- Run with Lua 5.4 from the repository root, or dofile() in Hammerspoon.
-- All events, focus changes, timers and canvases are isolated from the desktop.
local root = hs and hs.configdir or "."
local types = { keyDown = 1, flagsChanged = 2, leftMouseDown = 3, rightMouseDown = 4, otherMouseDown = 5 }
local secure, subrole, axError = false, nil, nil
local timeoutFailure
local now = 0
local pointer = { x = 0, y = 0 }
local onEvent, pending, timers, canvases = nil, {}, {}, {}
local function chain(self) return self end
local function handle()
    return { start = chain, stop = function(self) self.stopped = true end }
end
local function setTimeout(self, seconds)
    assert(seconds == 0.03)
    if timeoutFailure == self then return nil, "Unable to complete AX request" end
    return self
end
local field = { setTimeout = setTimeout, attributeValue = function(self, name)
    assert(timeoutFailure ~= self, "field query without a timeout")
    assert(name == "AXSubrole", "only field metadata may be read")
    return subrole, axError
end }
local app = { setTimeout = setTimeout, attributeValue = function(self, name)
    assert(timeoutFailure ~= self, "application query without a timeout")
    assert(name == "AXFocusedUIElement")
    return field
end }
local bounds = { x = 0, y = 0, w = 1200, h = 800 }
local screen = { frame = function() return bounds end }
local host = {
    application = { frontmostApplication = function() return app end },
    axuielement = { applicationElement = function(a) assert(not secure); return a end },
    eventtap = {
        event = { types = types, properties = {}, rawFlagMasks = {} },
        isSecureInputEnabled = function() return secure end,
        new = function(_, cb) onEvent = cb; return handle() end,
    },
    timer = {
        secondsSinceEpoch = function() return now end,
        doEvery = function(interval, cb)
            local t = handle()
            t.fire = cb
            timers[interval] = t
            return t
        end,
        doAfter = function(_, cb) pending[#pending + 1] = cb; return handle() end,
    },
    canvas = { windowLevels = {}, new = function(frame)
        local c = { bounds = frame, level = chain, behavior = chain, clickActivating = chain,
            frame = function(self, f) if not f then return self.bounds end; self.bounds = f; return self end,
            alpha = function(self, a) self.opacity = a; return self end,
            replaceElements = function(self, elements) self.elements = elements; return self end,
            show = function(self) self.visible = true; return self end,
            hide = function(self) self.visible = false; return self end,
            isShowing = function(self) return self.visible == true end,
            delete = function(self) self.visible = false end }
        canvases[#canvases + 1] = c
        return c
    end },
    styledtext = { validFont = function() return true end },
    drawing = { getTextDrawingSize = function(text) return { w = #text * 8 } end },
    mouse = { getCurrentScreen = function() return screen end, absolutePosition = function() return pointer end },
    keycodes = { map = { [0] = "a" } },
}

local keycast = assert(loadfile(root .. "/keycast.lua", "t", setmetatable({ hs = host }, { __index = _G })))()
keycast.config.enabled, keycast.config.hotkey, keycast.config.target = true, nil, "mouseScreen"
keycast.config.position = "bottomRight"
keycast.config.types.text, keycast.config.types.mouse, keycast.config.showModifiers = true, true, true
local function emit(kind, forbidReading, flags)
    local function check() assert(not forbidReading, "protected event was decoded") end
    assert(onEvent({
        getType = function() return kind end,
        getFlags = function() check(); return flags or {} end,
        getKeyCode = function() check(); return 0 end,
        getProperty = check, rawFlags = check,
    }) == false, "Keycast must pass input through")
end
local function drain()
    for _, cb in ipairs(pending) do cb() end
    pending = {}
end
local function expectVisible(...)
    local labels = { ... }
    local count = 0
    for _, c in ipairs(canvases) do
        if c.visible then
            count = count + 1
            assert(c.elements[2].text == labels[count], "unexpected overlay contents")
        end
    end
    assert(count == #labels, "unexpected number of visible overlays")
end

local notice = "🔒 安全输入 · 新按键已隐藏"
keycast.start()
keycast.config.maxRows = 1
emit(types.keyDown)
drain()
expectVisible("a")
emit(types.flagsChanged, false, { fn = true })
drain()
expectVisible("a", "fn")
emit(types.keyDown, true)
now = keycast.config.linger + keycast.config.fadeDuration / 2
local animation = timers[1 / 30]
animation.fire()
local fadingOpacity = canvases[1].opacity
assert(fadingOpacity > 0 and fadingOpacity < 1)
secure = true
local poll = timers[0.25]
poll.fire() -- Secure Input can withhold every event.
expectVisible("a", "fn", notice)
local noticeCanvas = canvases[#canvases]
local banner = noticeCanvas:frame()
assert(banner.y + banner.h == bounds.y + bounds.h - keycast.config.margin)
assert(banner.x + banner.w == bounds.x + bounds.w - keycast.config.margin)
assert(canvases[1].opacity == fadingOpacity, "entry must preserve an in-progress fade")
now = now + keycast.config.fadeDuration
animation.fire()
expectVisible("fn", notice)
local lastHistory = canvases[2].bounds
assert(lastHistory.y + lastHistory.h < banner.y, "history must move above the notice")
local hover = timers[1 / 20]
pointer = { x = banner.x + 5, y = banner.y + 5 }
hover.fire()
expectVisible("fn")
for _, kind in pairs(types) do emit(kind, true) end
poll.fire()
hover.fire()
expectVisible("fn")
assert(canvases[2].bounds.y == lastHistory.y, "hover must keep the bottom slot reserved")
pointer = { x = banner.x + banner.w, y = banner.y }
hover.fire()
expectVisible("fn", notice)
now = now + keycast.config.linger
animation.fire()
expectVisible(notice)
assert(animation.stopped, "the notice must outlive the history timer")
assert(noticeCanvas:frame().y == banner.y, "expiry must not move the notice")
pointer = { x = banner.x, y = banner.y }
hover.fire()
expectVisible()
bounds = { x = -1200, y = -60, w = 900, h = 700 }
poll.fire()
expectVisible(notice)
local moved = noticeCanvas:frame()
assert(moved.x + moved.w == bounds.x + bounds.w - keycast.config.margin)
assert(moved.y + moved.h == bounds.y + bounds.h - keycast.config.margin)
local count = #canvases
for _ = 1, 12 do poll.fire() end
assert(#canvases == count, "the same notice must persist")
for _, kind in pairs(types) do emit(kind, true) end
pointer = { x = moved.x + 10, y = moved.y + 10 }
hover.fire()
expectVisible()
secure = false
poll.fire()
assert(hover.stopped, "leaving a password field while hovered must stop tracking")
pointer = { x = 0, y = 0 }
hover.fire() -- A late tick must not resurrect a dismissed notice.
drain() -- A callback queued before entry cannot run even after exit.
expectVisible()

emit(types.keyDown)
drain()
subrole = "AXSecureTextField"
emit(types.keyDown, true) -- First key before the next poll.
expectVisible("a", notice)
subrole = nil
keycast.config.maxRows = 2
emit(types.keyDown) -- First ordinary key before the privacy poll sees the exit.
drain()
expectVisible("a", "a") -- A new text run even while the old one is visible.
emit(types.keyDown, true)
subrole = "AXSecureTextField"
drain() -- Focus changed between capture and drawing.
expectVisible("a", "a", notice)
keycast.setEnabled(false)
expectVisible()
assert(poll.stopped)
keycast.setEnabled(true)
expectVisible(notice) -- Enabled with a password field already focused.
subrole, axError = nil, "Unable to complete AX request"
poll = timers[0.25]
poll.fire()
expectVisible(notice)
axError = "Attribute is not supported by target"
poll.fire()
emit(types.keyDown)
drain()
expectVisible("a")
for _, element in ipairs({ app, field }) do
    timeoutFailure = element
    emit(types.keyDown, true)
    drain()
    expectVisible("a", notice)
    timeoutFailure = nil
    poll.fire()
    expectVisible("a")
end
keycast.stop()
expectVisible()
assert(poll.stopped)

-- A stationary pointer may already cover the notice on entry.
secure = true
pointer = { x = moved.x, y = moved.y }
keycast.start()
expectVisible()
keycast.setEnabled(false)
assert(timers[1 / 20].stopped)
keycast.stop()
return "Keycast privacy checks passed"
