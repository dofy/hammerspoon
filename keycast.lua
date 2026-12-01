-- Transient keystroke overlay. Configuration may be overridden in init.local.lua.
local M = {}
M.config = {
    enabled = false,
    hotkey = { mods = { "ctrl", "alt", "cmd" }, key = "k" },
    target = "focused", -- focused | mouse | mouseScreen
    position = "bottomLeft", -- topLeft | topRight | bottomLeft | bottomRight | center
    margin = 24,
    types = { shortcuts = true, text = false, special = true, mouse = false },
    showModifiers = false, -- show held modifiers until released
    modifierSides = "off", -- off | right | both: mark which side a modifier came from
    sideMarks = { left = "L", right = "R" },
    sideBadgeScale = 0.46, -- side badge edge as a fraction of fontSize
    modifierSpacing = 0.08, -- space between unbadged modifier symbols, as a fraction of fontSize
    modifierGap = 0.12, -- space between the modifiers and the key, as a fraction of fontSize
    sequenceDelay = 0.5, -- inactivity before starting a new text line
    linger = 2.0, -- seconds before fading
    fadeDuration = 0.2,
    floatDistance = 24, -- points a row drifts upward while fading out; 0 disables
    moveDuration = 0.15,
    maxRows = 6,
    repeatMode = "normal", -- normal | badge
    maxTextLength = 200, -- maximum Unicode code points kept in memory
    fontName = "JetBrainsMono Nerd Font",
    fontSize = 42,
    colors = { background = { white = 0, alpha = 0.8 }, text = { white = 1, alpha = 1 } },
}

local tap, binding, watchdog, animationTimer
local statusCanvas, statusTimer, statusFadeTimer
local activeFont
local active = false
local modifiersSuppressed = false
local rows, currentTextRow, lastRepeatRow, modifierRow = {}, nil, nil, nil
local special = {
    return_ = "↩", ["return"] = "↩", tab = "⇥", space = "␣", delete = "⌫",
    forwarddelete = "⌦", padenter = "↩", padclear = "⌧", help = "?⃝", escape = "⎋", left = "←", right = "→", up = "↑", down = "↓",
    home = "↖", ["end"] = "↘", pageup = "⇞", pagedown = "⇟",
}
local function windowFrame()
    if M.config.target == "mouseScreen" then
        local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
        return screen:frame(), screen
    end
    local win
    if M.config.target == "mouse" then
        local p = hs.mouse.absolutePosition()
        for _, candidate in ipairs(hs.window.orderedWindows()) do
            local f = candidate:frame()
            if candidate:isStandard() and p.x >= f.x and p.x < f.x + f.w and p.y >= f.y and p.y < f.y + f.h then
                win = candidate
                break
            end
        end
    else
        win = hs.window.focusedWindow()
    end
    if win then return win:frame(), win:screen() end
    local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
    return screen:frame(), screen
end

-- Each line has its own canvas and expiry, so old lines can move and fade independently.
local function clearRows()
    if animationTimer then animationTimer:stop(); animationTimer = nil end
    for _, row in ipairs(rows) do row.canvas:delete() end
    rows, currentTextRow, lastRepeatRow, modifierRow = {}, nil, nil, nil
    modifiersSuppressed = false
end

local superscriptDigits = { ["0"] = "⁰", ["1"] = "¹", ["2"] = "²", ["3"] = "³", ["4"] = "⁴", ["5"] = "⁵", ["6"] = "⁶", ["7"] = "⁷", ["8"] = "⁸", ["9"] = "⁹" }
local function countBadge(count)
    return (tostring(count):gsub("%d", superscriptDigits))
end
local function compactText(text)
    local parts, previous, count = {}, nil, 0
    local function flush()
        if previous then parts[#parts + 1] = previous .. (count > 1 and countBadge(count) or "") end
    end
    for _, code in utf8.codes(text) do
        local char = utf8.char(code)
        if char == previous then count = count + 1 else flush(); previous, count = char, 1 end
    end
    flush()
    return table.concat(parts)
end
local function displayText(row, text)
    if M.config.repeatMode ~= "badge" then return text end
    if row.kind == "text" then return compactText(text) end
    return text .. ((row.repeatCount or 1) > 1 and countBadge(row.repeatCount) or "")
end

local function resolveFont(preferred)
    if type(preferred) == "string" and hs.styledtext.validFont(preferred) then return preferred end
    if hs.styledtext.validFont("Menlo") then return "Menlo" end
    return ".AppleSystemUIFont"
end

local function layoutRows()
    local cfg = M.config
    local bounds, screen = windowFrame()
    if not screen then return end
    local visible = screen:frame()
    local left, top = math.max(bounds.x, visible.x), math.max(bounds.y, visible.y)
    local right, bottom = math.min(bounds.x + bounds.w, visible.x + visible.w), math.min(bounds.y + bounds.h, visible.y + visible.h)
    if right <= left or bottom <= top then left, top, right, bottom = visible.x, visible.y, visible.x + visible.w, visible.y + visible.h end
    local h = math.min(cfg.fontSize * 1.8, bottom - top)
    local stride, margin = h + 6, math.max(0, cfg.margin)
    for i, row in ipairs(rows) do
        local rawText = row.text
        local text = rawText and displayText(row, rawText)
        local size = not row.mouseButton and hs.drawing.getTextDrawingSize(text, { font = activeFont, size = cfg.fontSize })
        local maxWidth = math.max(1, right - left - 24)
        while size and size.w > maxWidth and utf8.len(rawText) and utf8.len(rawText) > 1 do
            rawText = rawText:sub(utf8.offset(rawText, 2))
            text = displayText(row, rawText)
            size = hs.drawing.getTextDrawingSize(text, { font = activeFont, size = cfg.fontSize })
        end
        -- Rows with modifiers lay each symbol out separately, leaving room for side
        -- badges and a gap before the key.
        local segments
        if size and row.marks and row.marks.len and rawText == row.text then
            local style = { font = activeFont, size = cfg.fontSize }
            local b = cfg.fontSize * (cfg.sideBadgeScale or 0.46)
            local markAt = {}
            for _, m in ipairs(row.marks) do markAt[m.at] = m.mark end
            segments = {}
            local cursor, pos = 0, 0
            for _, code in utf8.codes(text:sub(1, row.marks.len)) do
                local char = utf8.char(code)
                local mark = markAt[pos]
                if mark then cursor = cursor + (pos == 0 and b * 0.45 or b * 0.75)
                elseif pos > 0 then cursor = cursor + cfg.fontSize * (cfg.modifierSpacing or 0) end
                segments[#segments + 1] = { text = char, x = cursor, mark = mark }
                cursor = cursor + hs.drawing.getTextDrawingSize(char, style).w
                pos = pos + #char
            end
            local rest = text:sub(row.marks.len + 1)
            if rest ~= "" then
                cursor = cursor + cfg.fontSize * (cfg.modifierGap or 0)
                segments[#segments + 1] = { text = rest, x = cursor }
                cursor = cursor + hs.drawing.getTextDrawingSize(rest, style).w
            end
            size = { w = cursor, h = size.h }
        end
        local w = math.min(math.max((size and size.w or cfg.fontSize) + 24, 42), right - left)
        local x = cfg.position:find("Right") and right - w - margin or left + margin
        local baseY = cfg.position:find("top") and top + margin + (i - 1) * stride or bottom - h - margin - (#rows - i) * stride
        if cfg.position == "center" then x, baseY = left + (right - left - w) / 2, top + (bottom - top - h) / 2 - (#rows - i) * stride end
        x, baseY = math.max(left, math.min(x, right - w)), math.max(top, math.min(baseY, bottom - h))
        local oldFrame = row.canvas:frame()
        row.fromY = row.placed and oldFrame.y + (row.floatOffset or 0) or baseY
        -- A fading row pushed aside would vanish mid-move, reading as hidden behind
        -- the new row; rewind its fade so it outlives the move.
        if row.placed and row ~= modifierRow and row.targetY and baseY ~= row.targetY then
            local now = hs.timer.secondsSinceEpoch()
            local latest = cfg.linger + math.max(0, math.max(0, cfg.fadeDuration) - cfg.moveDuration)
            if now - row.updatedAt > latest then row.updatedAt = now - latest end
        end
        row.targetY, row.moveStarted, row.placed = baseY, hs.timer.secondsSinceEpoch(), true
        row.canvas:frame({ x = x, y = row.fromY - (row.floatOffset or 0), w = w, h = h })
        local elements = { { type = "rectangle", action = "fill", roundedRectRadii = { xRadius = 7, yRadius = 7 }, fillColor = cfg.colors.background } }
        if row.mouseButton then
            local mw, mh = cfg.fontSize * 0.75, cfg.fontSize * 1.12
            local mx, my = (w - mw) / 2, (h - mh) / 2
            local outline, radii = { x = mx, y = my, w = mw, h = mh }, { xRadius = mw / 2, yRadius = mw / 2 }
            if row.mouseButton == "left" or row.mouseButton == "right" or row.mouseButton == "middle" then
                elements[#elements + 1] = { type = "rectangle", action = "clip", roundedRectRadii = radii, frame = outline }
                elements[#elements + 1] = { type = "rectangle", action = "fill", fillColor = cfg.colors.text,
                    frame = { x = row.mouseButton == "right" and mx + mw / 2 or mx, y = my,
                        w = row.mouseButton == "middle" and mw or mw / 2, h = mh } }
                elements[#elements + 1] = { type = "resetClip" }
            end
            elements[#elements + 1] = { type = "rectangle", action = "stroke", strokeColor = cfg.colors.text, strokeWidth = 1.5, roundedRectRadii = radii, frame = outline }
        else
            local textY = (h - cfg.fontSize * 1.3) / 2
            if not segments then
                elements[#elements + 1] = { type = "text", text = text, textColor = cfg.colors.text, textFont = activeFont, textSize = cfg.fontSize,
                    textAlignment = "center", frame = { x = 6, y = textY, w = w - 12, h = cfg.fontSize * 1.3 } }
            else
                -- Side badges: an inverted rounded square on the lower-left corner of each marked symbol.
                local startX = (w - size.w) / 2
                local b = cfg.fontSize * (cfg.sideBadgeScale or 0.46)
                local badgeColor = {}
                for k, v in pairs(cfg.colors.background) do badgeColor[k] = v end
                badgeColor.alpha = 1
                for _, seg in ipairs(segments) do
                    elements[#elements + 1] = { type = "text", text = seg.text, textColor = cfg.colors.text, textFont = activeFont,
                        textSize = cfg.fontSize, frame = { x = startX + seg.x, y = textY, w = w, h = cfg.fontSize * 1.3 } }
                end
                for _, seg in ipairs(segments) do
                    if seg.mark then
                        local bx = startX + seg.x - b * 0.45
                        local by = textY + cfg.fontSize * 1.0 - b * 0.6
                        elements[#elements + 1] = { type = "rectangle", action = "strokeAndFill", fillColor = cfg.colors.text,
                            strokeColor = badgeColor, strokeWidth = math.max(1.5, b * 0.12), roundedRectRadii = { xRadius = b * 0.25, yRadius = b * 0.25 }, frame = { x = bx, y = by, w = b, h = b } }
                        elements[#elements + 1] = { type = "text", text = seg.mark, textColor = badgeColor, textFont = activeFont,
                            textSize = b * 0.8, textAlignment = "center", frame = { x = bx, y = by + b * 0.02, w = b, h = b * 1.2 } }
                    end
                end
            end
        end
        row.canvas:replaceElements(elements):show()
    end
end

local function animateRows()
    local now, cfg = hs.timer.secondsSinceEpoch(), M.config
    for i = #rows, 1, -1 do
        local row = rows[i]
        local elapsed = now - row.updatedAt
        local fade = math.max(0, cfg.fadeDuration)
        if row ~= modifierRow and elapsed >= cfg.linger + fade then
            if currentTextRow == row then currentTextRow = nil end
            if lastRepeatRow == row then lastRepeatRow = nil end
            row.canvas:delete(); table.remove(rows, i)
        else
            local opacity = (row == modifierRow or elapsed <= cfg.linger) and 1 or 1 - (elapsed - cfg.linger) / math.max(fade, 0.001)
            row.canvas:alpha(math.max(0, math.min(1, opacity)))
            local t = math.min(1, (now - row.moveStarted) / math.max(cfg.moveDuration, 0.001))
            local f = row.canvas:frame()
            f.y = row.fromY + (row.targetY - row.fromY) * (1 - (1 - t) * (1 - t))
            -- Fading rows drift upward, accelerating as they go.
            row.floatOffset = 0
            if row ~= modifierRow and elapsed > cfg.linger then
                local p = math.min(1, (elapsed - cfg.linger) / math.max(fade, 0.001))
                row.floatOffset = (cfg.floatDistance or 0) * p * p
            end
            f.y = f.y - row.floatOffset
            row.canvas:frame(f)
        end
    end
    if #rows == 0 and animationTimer then animationTimer:stop(); animationTimer = nil end
end

local function show(text, mouseButton, row, kind, repeatCount, marks)
    if not active then return end
    if not row then
        local c = hs.canvas.new({ x = 0, y = 0, w = 1, h = 1 })
        c:level(hs.canvas.windowLevels.overlay)
        c:behavior({ "canJoinAllSpaces", "fullScreenAuxiliary", "stationary", "ignoresCycle" })
        c:clickActivating(false)
        row = { canvas = c }
        rows[#rows + 1] = row
        -- The held-modifier indicator gets a separate slot from the history.
        local limit = math.max(1, M.config.maxRows) + ((modifierRow or kind == "modifiers") and 1 or 0)
        while #rows > limit do
            local index = rows[1] == modifierRow and 2 or 1
            local old = table.remove(rows, index)
            if currentTextRow == old then currentTextRow = nil end
            if lastRepeatRow == old then lastRepeatRow = nil end
            old.canvas:delete()
        end
    end
    row.text, row.mouseButton, row.kind, row.repeatCount, row.updatedAt = text, mouseButton, kind, repeatCount, hs.timer.secondsSinceEpoch()
    row.marks = marks
    row.canvas:alpha(1)
    layoutRows()
    if not animationTimer then animationTimer = hs.timer.doEvery(1 / 30, animateRows) end
    return row
end

-- macOS virtual key codes identify physical key positions. These labels follow
-- a US ANSI keyboard, independently of the current input method or layout.
local physicalKeys = {
    [0] = {"a", "A"}, [1] = {"s", "S"}, [2] = {"d", "D"}, [3] = {"f", "F"},
    [4] = {"h", "H"}, [5] = {"g", "G"}, [6] = {"z", "Z"}, [7] = {"x", "X"},
    [8] = {"c", "C"}, [9] = {"v", "V"}, [11] = {"b", "B"}, [12] = {"q", "Q"},
    [13] = {"w", "W"}, [14] = {"e", "E"}, [15] = {"r", "R"}, [16] = {"y", "Y"},
    [17] = {"t", "T"}, [18] = {"1", "!"}, [19] = {"2", "@"}, [20] = {"3", "#"},
    [21] = {"4", "$"}, [22] = {"6", "^"}, [23] = {"5", "%"}, [24] = {"=", "+"},
    [25] = {"9", "("}, [26] = {"7", "&"}, [27] = {"-", "_"}, [28] = {"8", "*"},
    [29] = {"0", ")"}, [30] = {"]", "}"}, [31] = {"o", "O"}, [32] = {"u", "U"},
    [33] = {"[", "{"}, [34] = {"i", "I"}, [35] = {"p", "P"}, [37] = {"l", "L"},
    [38] = {"j", "J"}, [39] = {"'", "\""}, [40] = {"k", "K"}, [41] = {";", ":"},
    [42] = {"\\", "|"}, [43] = {",", "<"}, [44] = {"/", "?"}, [45] = {"n", "N"},
    [46] = {"m", "M"}, [47] = {".", ">"}, [50] = {"`", "~"},
    [65] = {".", "."}, [67] = {"*", "*"}, [69] = {"+", "+"}, [75] = {"/", "/"},
    [78] = {"-", "-"}, [81] = {"=", "="}, [82] = {"0", "0"}, [83] = {"1", "1"},
    [84] = {"2", "2"}, [85] = {"3", "3"}, [86] = {"4", "4"}, [87] = {"5", "5"},
    [88] = {"6", "6"}, [89] = {"7", "7"}, [91] = {"8", "8"}, [92] = {"9", "9"},
}

-- getFlags() merges both sides, so sides come from the device bits in rawFlags().
-- Keyboards that leave those bits unset fall back to the plain symbol.
local masks = hs.eventtap.event.rawFlagMasks
local modifierOrder = {
    { "ctrl", "⌃", masks.deviceLeftControl, masks.deviceRightControl },
    { "alt", "⌥", masks.deviceLeftAlternate, masks.deviceRightAlternate },
    { "shift", "⇧", masks.deviceLeftShift, masks.deviceRightShift },
    { "cmd", "⌘", masks.deviceLeftCommand, masks.deviceRightCommand },
}
-- Returns the symbols plus a list of corner badges, each anchored at a byte offset
-- into the label, so the side letter is drawn on the symbol instead of beside it.
local function modifierLabel(flags, raw, skipShift)
    local mode, names = M.config.modifierSides, M.config.sideMarks or {}
    local label, marks = "", {}
    local function add(symbol, mark)
        if mark and mark ~= "" then marks[#marks + 1] = { at = #label, mark = mark } end
        label = label .. symbol
    end
    for _, m in ipairs(modifierOrder) do
        local name, symbol, leftMask, rightMask = m[1], m[2], m[3], m[4]
        if flags[name] and not (name == "shift" and skipShift) then
            local left = raw and raw & leftMask ~= 0
            local right = raw and raw & rightMask ~= 0
            if mode == "off" or (not left and not right) then add(symbol)
            else
                if left then add(symbol, mode == "both" and names.left or nil) end
                if right then add(symbol, names.right) end
            end
        end
    end
    if label ~= "" then marks.len = #label end
    return label, marks
end
local function marksKey(marks)
    local parts = {}
    for _, m in ipairs(marks or {}) do parts[#parts + 1] = m.at .. m.mark end
    return table.concat(parts, ",")
end

local function keyText(event)
    local flags, code = event:getFlags(), event:getKeyCode()
    local name = hs.keycodes.map[code] or ""
    local isShortcut = flags.cmd or flags.alt or flags.ctrl
    local isSpecial = special[name] ~= nil or name:match("^f%d+$") ~= nil
    local allowed = M.config.types
    if isShortcut and not allowed.shortcuts then return end
    local isText = not isShortcut and (not isSpecial or (name == "space" and allowed.text))
    if not isShortcut and isSpecial and not isText and not allowed.special then return end
    if isText and not allowed.text then return end
    local key = special[name]
    if not key then
        if isSpecial then key = name:upper()
        else
            local labels = physicalKeys[code]
            if not labels then return end
            -- A shortcut shows the key's base symbol; Shift is shown separately.
            key = isShortcut and labels[1]:upper() or labels[flags.shift and 2 or 1]
        end
    end
    if key == "" or key:match("^%c") then
        if isText then return end
        key = name:upper()
    end
    if key == "" then return end
    local mods, marks = modifierLabel(flags, event:rawFlags(), not (isShortcut or isSpecial))
    return mods .. key, isText and "text" or "action", isShortcut, marks
end

-- End a text run after showing a space or punctuation, including common CJK punctuation.
local punctuation = {}
for _, code in utf8.codes("，。！？、；：‘’“”（）【】《》〈〉「」『』〔〕［］｛｝…—～·﹏．，｡､！？：；＂＇／＼＠＃＄％＆＊＋＝－＿｜") do
    punctuation[utf8.char(code)] = true
end
local function endsTextRun(label)
    if label == "␣" then return true end
    local last
    for _, code in utf8.codes(label) do last = utf8.char(code) end
    return last ~= nil and (punctuation[last] == true or last:match("^[%p]$") ~= nil)
end

local function handleKey(event)
    local label, kind, _, marks = keyText(event)
    if not label then
        lastRepeatRow = nil
        local flags = event:getFlags()
        if flags.cmd or flags.alt or flags.ctrl then currentTextRow = nil end
        return
    end
    local now = hs.timer.secondsSinceEpoch()
    local repeatLabel = label .. "|" .. marksKey(marks)
    local repeating = M.config.repeatMode == "badge" and lastRepeatRow and lastRepeatRow.repeatLabel == repeatLabel
        and lastRepeatRow.kind == kind and now - lastRepeatRow.updatedAt <= M.config.sequenceDelay
    if kind == "text" then
        if currentTextRow and now - currentTextRow.updatedAt > M.config.sequenceDelay then currentTextRow = nil end
        local row = currentTextRow or (repeating and lastRepeatRow or nil)
        local text = (row and row.text or "") .. label
        local length = utf8.len(text)
        local limit = math.max(1, math.floor(M.config.maxTextLength))
        if length and length > limit then text = text:sub(utf8.offset(text, length - limit + 1)) end
        currentTextRow = show(text, nil, row, kind)
        currentTextRow.repeatLabel = repeatLabel
        lastRepeatRow = currentTextRow
        if endsTextRun(label) then currentTextRow = nil end
    else
        currentTextRow = nil
        local row = repeating and lastRepeatRow or nil
        local count = row and (row.repeatCount or 1) + 1 or 1
        lastRepeatRow = show(label, nil, row, kind, count, marks)
        lastRepeatRow.repeatLabel = repeatLabel
    end
end

local function removeModifierRow()
    if not modifierRow then return end
    for i, row in ipairs(rows) do
        if row == modifierRow then
            row.canvas:delete()
            table.remove(rows, i)
            break
        end
    end
    modifierRow = nil
    if #rows > 0 then layoutRows()
    elseif animationTimer then animationTimer:stop(); animationTimer = nil end
end

local function handleModifiers(flags, raw)
    local label, marks = modifierLabel(flags, raw)
    if flags.fn then label = label .. "fn" end
    if label == "" then
        modifiersSuppressed = false
        removeModifierRow()
    elseif not modifiersSuppressed then
        modifierRow = show(label, nil, modifierRow, "modifiers", nil, marks)
    end
end

local function processKey(event)
    if modifierRow then
        modifiersSuppressed = true
        removeModifierRow()
    end
    handleKey(event)
end

function M.setEnabled(enabled)
    active = enabled
    if tap then if active then tap:start() else tap:stop() end end
    if not active then clearRows() end
end

local function showToggleStatus()
    local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
    if not screen then return end
    local bounds = screen:fullFrame()
    local w, h = 220, 68
    local frame = { x = bounds.x + (bounds.w - w) / 2, y = bounds.y + (bounds.h - h) / 2, w = w, h = h }
    if statusTimer then statusTimer:stop(); statusTimer = nil end
    if statusFadeTimer then statusFadeTimer:stop(); statusFadeTimer = nil end
    if not statusCanvas then
        statusCanvas = hs.canvas.new(frame)
        statusCanvas:level(hs.canvas.windowLevels.overlay)
        statusCanvas:behavior({ "canJoinAllSpaces", "fullScreenAuxiliary", "stationary", "ignoresCycle" })
        statusCanvas:clickActivating(false)
    end
    statusCanvas:hide()
    statusCanvas:alpha(1)
    statusCanvas:frame(frame)
    statusCanvas:replaceElements({
        { type = "rectangle", action = "fill", roundedRectRadii = { xRadius = 16, yRadius = 16 }, fillColor = { white = 0, alpha = 0.85 } },
        { type = "text", text = "Keycast " .. (active and "✓" or "✕"), textColor = { white = 1 }, textSize = 27,
            textAlignment = "center", frame = { x = 8, y = 16, w = w - 16, h = 36 } },
    }):show()
    statusTimer = hs.timer.doAfter(1, function()
        statusTimer = nil
        local start = hs.timer.secondsSinceEpoch()
        statusFadeTimer = hs.timer.doEvery(1 / 30, function()
            local opacity = math.max(0, 1 - (hs.timer.secondsSinceEpoch() - start) / 0.2)
            if statusCanvas then statusCanvas:alpha(opacity) end
            if opacity <= 0 then
                if statusCanvas then statusCanvas:hide() end
                if statusFadeTimer then statusFadeTimer:stop(); statusFadeTimer = nil end
            end
        end)
    end)
end

function M.toggle()
    M.setEnabled(not active)
    showToggleStatus()
end
function M.stop()
    M.setEnabled(false)
    if statusTimer then statusTimer:stop(); statusTimer = nil end
    if statusFadeTimer then statusFadeTimer:stop(); statusFadeTimer = nil end
    if statusCanvas then statusCanvas:delete(); statusCanvas = nil end
    if binding then binding:delete(); binding = nil end
    if watchdog then watchdog:stop(); watchdog = nil end
    tap = nil
end
function M.start()
    M.stop()
    activeFont = resolveFont(M.config.fontName)
    local types = hs.eventtap.event.types
    tap = hs.eventtap.new({ types.keyDown, types.flagsChanged, types.leftMouseDown, types.rightMouseDown, types.otherMouseDown }, function(event)
        if event:getType() == types.flagsChanged then
            if M.config.showModifiers then
                local flags, raw = event:getFlags(), event:rawFlags()
                hs.timer.doAfter(0, function() if active then handleModifiers(flags, raw) end end)
            end
            return false
        end
        if event:getType() == types.keyDown then
            hs.timer.doAfter(0, function() if active then processKey(event) end end)
            return false
        end
        local mouseButton
        if M.config.types.mouse then
            if event:getType() == types.leftMouseDown then mouseButton = "left"
            elseif event:getType() == types.rightMouseDown then mouseButton = "right"
            elseif event:getType() == types.otherMouseDown then
                mouseButton = event:getProperty(hs.eventtap.event.properties.mouseEventButtonNumber) == 2 and "middle" or "other"
            end
        end
        if mouseButton then hs.timer.doAfter(0, function()
            if active then currentTextRow = nil; lastRepeatRow = nil; show(nil, mouseButton) end
        end) end
        return false
    end)
    local hotkey = M.config.hotkey
    if hotkey then binding = hs.hotkey.bind(hotkey.mods, hotkey.key, M.toggle) end
    M.setEnabled(M.config.enabled)
    watchdog = hs.timer.doEvery(5, function() if active and tap and not tap:isEnabled() then tap:start() end end)
end
return M
