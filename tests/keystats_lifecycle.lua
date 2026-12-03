-- Run from the repository root with Lua or LuaJIT, in a standalone process.
local function noop() end
local handle = { start = function(self) return self end, stop = noop }
local function newHandle() return handle end
local db = {
    exec = function() return 0 end,
    close = noop, nrows = function() return function() return nil end end,
    prepare = function()
        return { bind_values = noop, step = noop, reset = noop, finalize = noop }
    end,
}
package.preload["hs.sqlite3"] = function() return { open = function() return db end, OK = 0 } end
local tasks, retries = {}, {}
hs = {
    logger = { new = function() return { i = noop, f = noop, wf = noop } end },
    execute = noop, configdir = ".", fs = { attributes = function() return true end },
    keycodes = { map = {} }, application = { frontmostApplication = noop, watcher = { new = newHandle } },
    eventtap = { event = { types = { keyDown = 1 } }, new = newHandle },
    timer = { doEvery = newHandle, doAfter = function(_, callback)
        local timer = { fire = callback, stop = function(self) self.stopped = true end }
        retries[#retries + 1] = timer
        return timer
    end },
    task = { new = function(_, onExit)
        local task = { start = function() return true end, terminate = noop,
                       isRunning = function() return true end, onExit = onExit }
        tasks[#tasks + 1] = task
        return task
    end },
}

local collector = assert(loadfile("keystats.lua"))()
local calls = 0
local function previous() calls = calls + 1 end

hs.shutdownCallback = previous
collector.start()
hs.shutdownCallback()
assert(calls == 1, "shutdown must chain to the original callback")
collector.stop()
assert(hs.shutdownCallback == previous, "stop must restore the original callback")

collector.start()
local oldTask = tasks[#tasks]
collector.start()
oldTask.onExit(0, "", "")
assert(#retries == 0, "a stopped server must not restart after the collector starts again")
hs.shutdownCallback()
assert(calls == 2, "shutdown after restart must call the original callback once")
collector.stop()

collector.start()
local retained = hs.shutdownCallback
local otherCalls = 0
local function other()
    otherCalls = otherCalls + 1
    retained()
end
hs.shutdownCallback = other
collector.stop()
assert(hs.shutdownCallback == other, "stop must preserve a later owner's callback")
collector.start()
hs.shutdownCallback()
assert(calls == 3 and otherCalls == 1, "the retained callback must still chain once")
collector.stop()

collector.start()
tasks[#tasks].onExit(1, "", "unplanned exit")
assert(#retries == 1, "an unexpected exit must schedule a retry")
collector.stop()
assert(retries[1].stopped, "stop must cancel a pending retry")
collector.start()
retries[1].fire()
tasks[#tasks].onExit(1, "", "unplanned exit")
local count = #tasks
retries[2].fire()
assert(#tasks == count + 1, "the current server must still restart")
collector.stop()

hs.shutdownCallback = nil
collector.start()
collector.stop()
collector.stop()
assert(hs.shutdownCallback == nil, "stop must restore an absent callback")
print("Keystats lifecycle OK")
