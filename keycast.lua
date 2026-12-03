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
local privacyCanvas, privacyBounds, hoverTimer
local privacyTimer, inputPaused, inputGeneration = nil, false, 0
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
        return screen and screen:frame(), screen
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
    return screen and screen:frame(), screen
end

-- Each line has its own canvas and expiry, so old lines can move and fade independently.
local dropRow
local function clearRows()
    if animationTimer then animationTimer:stop(); animationTimer = nil end
    while #rows > 0 do dropRow(#rows) end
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

-- Fixed proportions of the overlay. Sizes marked "x fontSize" scale with the text;
-- the rest are points. Badge entries are fractions of the badge edge.
local LAYOUT = {
    rowHeight = 1.8, -- x fontSize
    rowGap = 6,
    textHeight = 1.3, -- x fontSize
    padding = 24, -- horizontal padding around the text, both sides together
    textInset = 6,
    minWidth = 42,
    cornerRadius = 7,
    mouse = { w = 0.75, h = 1.12, strokeWidth = 1.5 }, -- x fontSize, except strokeWidth
    badge = {
        overhang = 0.45, -- how far a badge reaches left of its symbol
        spacing = 0.75, -- room before a badged symbol that follows another
        baseline = 1.0, -- x fontSize below the text frame top
        rise = 0.6, -- part of the badge above the baseline
        strokeWidth = 0.12, minStrokeWidth = 1.5,
        radius = 0.25,
        textSize = 0.8, textHeight = 1.2, textNudge = 0.02,
    },
}

local function newOverlayCanvas(frame)
    local c = hs.canvas.new(frame)
    c:level(hs.canvas.windowLevels.overlay)
    c:behavior({ "canJoinAllSpaces", "fullScreenAuxiliary", "stationary", "ignoresCycle" })
    c:clickActivating(false)
    return c
end

-- Removes rows[index] and forgets every reference to it.
function dropRow(index)
    local row = table.remove(rows, index)
    if currentTextRow == row then currentTextRow = nil end
    if lastRepeatRow == row then lastRepeatRow = nil end
    if modifierRow == row then modifierRow = nil end
    row.canvas:delete()
end

-- Fade progress: 0 until linger has passed, 1 once fully faded, beyond 1 after.
-- Persistent rows (held modifiers) never fade.
local function fadeProgress(row, now)
    local cfg = M.config
    local elapsed = now - row.fadeFrom
    if row.persistent or elapsed <= cfg.linger then return 0 end
    return (elapsed - cfg.linger) / math.max(cfg.fadeDuration, 0.001)
end

local function badgeSize()
    return M.config.fontSize * M.config.sideBadgeScale
end

-- The area rows may occupy: the target window clipped to its screen's visible frame.
local function overlayBounds()
    local bounds, screen = windowFrame()
    if not screen then return end
    local visible = screen:frame()
    local left, top = math.max(bounds.x, visible.x), math.max(bounds.y, visible.y)
    local right, bottom = math.min(bounds.x + bounds.w, visible.x + visible.w), math.min(bounds.y + bounds.h, visible.y + visible.h)
    if right <= left or bottom <= top then left, top, right, bottom = visible.x, visible.y, visible.x + visible.w, visible.y + visible.h end
    return left, top, right, bottom
end

-- Rows with modifiers lay each symbol out separately, leaving room for side
-- badges and a gap before the key. Returns the segments and their total width.
local function segmentRow(row, text)
    local cfg = M.config
    local style = { font = activeFont, size = cfg.fontSize }
    local b = badgeSize()
    local markAt = {}
    for _, m in ipairs(row.marks) do markAt[m.at] = m.mark end
    local segments = {}
    local cursor, pos = 0, 0
    for _, code in utf8.codes(text:sub(1, row.marks.len)) do
        local char = utf8.char(code)
        local mark = markAt[pos]
        if mark then cursor = cursor + (pos == 0 and b * LAYOUT.badge.overhang or b * LAYOUT.badge.spacing)
        elseif pos > 0 then cursor = cursor + cfg.fontSize * cfg.modifierSpacing end
        segments[#segments + 1] = { text = char, x = cursor, mark = mark }
        cursor = cursor + hs.drawing.getTextDrawingSize(char, style).w
        pos = pos + #char
    end
    local rest = text:sub(row.marks.len + 1)
    if rest ~= "" then
        cursor = cursor + cfg.fontSize * cfg.modifierGap
        segments[#segments + 1] = { text = rest, x = cursor }
        cursor = cursor + hs.drawing.getTextDrawingSize(rest, style).w
    end
    return segments, cursor
end

-- Returns the text to draw, its width (nil for mouse rows) and, for modifier rows,
-- its segments. Text that is too wide loses characters from the front.
local function measureRow(row, maxWidth)
    if row.mouseButton then return end
    local style = { font = activeFont, size = M.config.fontSize }
    local rawText = row.text
    local text = displayText(row, rawText)
    local width = hs.drawing.getTextDrawingSize(text, style).w
    while width > maxWidth and utf8.len(rawText) and utf8.len(rawText) > 1 do
        rawText = rawText:sub(utf8.offset(rawText, 2))
        text = displayText(row, rawText)
        width = hs.drawing.getTextDrawingSize(text, style).w
    end
    local segments
    if row.marks and row.marks.len and rawText == row.text then segments, width = segmentRow(row, text) end
    return text, width, segments
end

-- Gives the row its slot; animateRows eases row.y there from where it is now.
-- row.y is the slot position without the fade-out float.
local function placeRow(row, frame, preserveFade)
    local cfg = M.config
    local now = hs.timer.secondsSinceEpoch()
    -- A fading row pushed aside would vanish mid-move, reading as hidden behind
    -- the new row; rewind its fade so it outlives the move.
    if not preserveFade and row.y and not row.persistent and frame.y ~= row.targetY then
        local latest = cfg.linger + math.max(0, math.max(0, cfg.fadeDuration) - cfg.moveDuration)
        if now - row.fadeFrom > latest then
            row.fadeFrom = now - latest
            local progress = fadeProgress(row, now)
            row.floatOffset = cfg.floatDistance * progress * progress
        end
    end
    row.fromY = row.y or frame.y
    row.y, row.targetY, row.moveStarted = row.fromY, frame.y, now
    row.x, row.w, row.h = frame.x, frame.w, frame.h
    row.canvas:frame({ x = row.x, y = row.y - row.floatOffset, w = row.w, h = row.h })
end

local function drawMouse(elements, button, w, h)
    local cfg = M.config
    local mw, mh = cfg.fontSize * LAYOUT.mouse.w, cfg.fontSize * LAYOUT.mouse.h
    local mx, my = (w - mw) / 2, (h - mh) / 2
    local outline, radii = { x = mx, y = my, w = mw, h = mh }, { xRadius = mw / 2, yRadius = mw / 2 }
    if button == "left" or button == "right" or button == "middle" then
        elements[#elements + 1] = { type = "rectangle", action = "clip", roundedRectRadii = radii, frame = outline }
        elements[#elements + 1] = { type = "rectangle", action = "fill", fillColor = cfg.colors.text,
            frame = { x = button == "right" and mx + mw / 2 or mx, y = my,
                w = button == "middle" and mw or mw / 2, h = mh } }
        elements[#elements + 1] = { type = "resetClip" }
    end
    elements[#elements + 1] = { type = "rectangle", action = "stroke", strokeColor = cfg.colors.text, strokeWidth = LAYOUT.mouse.strokeWidth, roundedRectRadii = radii, frame = outline }
end

-- Side badges: an inverted rounded square on the lower-left corner of each marked symbol.
local function drawSegments(elements, segments, w, textWidth, textY)
    local cfg = M.config
    local startX = (w - textWidth) / 2
    local B = LAYOUT.badge
    local b = badgeSize()
    local badgeColor = {}
    for k, v in pairs(cfg.colors.background) do badgeColor[k] = v end
    badgeColor.alpha = 1
    for _, seg in ipairs(segments) do
        elements[#elements + 1] = { type = "text", text = seg.text, textColor = cfg.colors.text, textFont = activeFont,
            textSize = cfg.fontSize, frame = { x = startX + seg.x, y = textY, w = w, h = cfg.fontSize * LAYOUT.textHeight } }
    end
    for _, seg in ipairs(segments) do
        if seg.mark then
            local bx = startX + seg.x - b * B.overhang
            local by = textY + cfg.fontSize * B.baseline - b * B.rise
            elements[#elements + 1] = { type = "rectangle", action = "strokeAndFill", fillColor = cfg.colors.text,
                strokeColor = badgeColor, strokeWidth = math.max(B.minStrokeWidth, b * B.strokeWidth), roundedRectRadii = { xRadius = b * B.radius, yRadius = b * B.radius }, frame = { x = bx, y = by, w = b, h = b } }
            elements[#elements + 1] = { type = "text", text = seg.mark, textColor = badgeColor, textFont = activeFont,
                textSize = b * B.textSize, textAlignment = "center", frame = { x = bx, y = by + b * B.textNudge, w = b, h = b * B.textHeight } }
        end
    end
end

local function renderRow(row, w, h, text, width, segments)
    local cfg = M.config
    local elements = { { type = "rectangle", action = "fill", roundedRectRadii = { xRadius = LAYOUT.cornerRadius, yRadius = LAYOUT.cornerRadius }, fillColor = cfg.colors.background } }
    if row.mouseButton then
        drawMouse(elements, row.mouseButton, w, h)
    else
        local textY = (h - cfg.fontSize * LAYOUT.textHeight) / 2
        if segments then drawSegments(elements, segments, w, width, textY)
        else
            elements[#elements + 1] = { type = "text", text = text, textColor = cfg.colors.text, textFont = activeFont, textSize = cfg.fontSize,
                textAlignment = "center", frame = { x = LAYOUT.textInset, y = textY, w = w - 2 * LAYOUT.textInset, h = cfg.fontSize * LAYOUT.textHeight } }
        end
    end
    row.canvas:replaceElements(elements):show()
end

-- Offset is the distance from the newest row's slot, away from the anchor.
local function overlayFrame(left, top, right, bottom, w, h, offset)
    local position, margin = M.config.position, math.max(0, M.config.margin)
    local x = position:find("Right") and right - w - margin or left + margin
    local y = position:find("top") and top + margin + offset or bottom - h - margin - offset
    if position == "center" then
        x, y = left + (right - left - w) / 2, top + (bottom - top - h) / 2 - offset
    end
    return { x = math.max(left, math.min(x, right - w)), y = math.max(top, math.min(y, bottom - h)), w = w, h = h }
end

local function dismissPrivacyNotice()
    if hoverTimer then hoverTimer:stop(); hoverTimer = nil end
    if privacyCanvas then privacyCanvas:delete(); privacyCanvas = nil end
    privacyBounds = nil
end

local function updateNoticeHover()
    if not privacyCanvas then return end
    -- The frame remains available while hidden. No mouse events are captured.
    local f, p = privacyCanvas:frame(), hs.mouse.absolutePosition()
    local inside = p.x >= f.x and p.x < f.x + f.w and p.y >= f.y and p.y < f.y + f.h
    if inside and privacyCanvas:isShowing() then privacyCanvas:hide()
    elseif not inside and not privacyCanvas:isShowing() then privacyCanvas:show() end
end

local function positionPrivacyNotice(left, top, right, bottom)
    local cfg = M.config
    local style = { font = ".AppleSystemUIFont", size = math.min(18, cfg.fontSize) }
    local label = "🔒 安全输入 · 新按键已隐藏"
    local function width(text)
        return hs.drawing.getTextDrawingSize(text, style).w + LAYOUT.padding
    end
    local w = width(label)
    if w > right - left then label = "🔒"; w = math.min(width(label), right - left) end
    local h = math.min(style.size * 2, bottom - top)
    local frame = overlayFrame(left, top, right, bottom, w, h, 0)
    frame.y = math.max(top, bottom - h - math.max(0, cfg.margin))
    local textHeight = style.size * LAYOUT.textHeight
    if privacyCanvas then privacyCanvas:frame(frame) else privacyCanvas = newOverlayCanvas(frame) end
    privacyCanvas:replaceElements({
        { type = "rectangle", action = "fill", roundedRectRadii = { xRadius = h / 2, yRadius = h / 2 }, fillColor = cfg.colors.background },
        { type = "text", text = label, textColor = cfg.colors.text, textFont = style.font, textSize = style.size,
            textAlignment = "center", frame = { x = 0, y = (h - textHeight) / 2, w = w, h = textHeight } },
    })
    updateNoticeHover()
    if not hoverTimer then hoverTimer = hs.timer.doEvery(1 / 20, updateNoticeHover) end
    return frame.y
end

local function layoutRows(preserveFade)
    local cfg = M.config
    local left, top, right, bottom = overlayBounds()
    if not left then
        if privacyCanvas then dismissPrivacyNotice() end
        return
    end
    local noticeTop
    if inputPaused then
        -- Only the target can move while input is paused. Repeated privacy
        -- polls must not restart the history's movement or fade.
        if privacyBounds and privacyBounds.left == left and privacyBounds.top == top
            and privacyBounds.right == right and privacyBounds.bottom == bottom then return end
        privacyBounds = { left = left, top = top, right = right, bottom = bottom }
        noticeTop = positionPrivacyNotice(left, top, right, bottom)
    end
    local h = math.min(cfg.fontSize * LAYOUT.rowHeight, bottom - top)
    local stride = h + LAYOUT.rowGap
    for i, row in ipairs(rows) do
        local text, width, segments = measureRow(row, math.max(1, right - left - LAYOUT.padding))
        local w = math.min(math.max((width or cfg.fontSize) + LAYOUT.padding, LAYOUT.minWidth), right - left)
        local slot = cfg.position:find("top") and i - 1 or #rows - i
        local frame = overlayFrame(left, top, right, bottom, w, h, slot * stride)
        if noticeTop then
            local maxBottom = noticeTop - LAYOUT.rowGap - (#rows - i) * stride
            frame.y = math.max(top, math.min(frame.y, maxBottom - h))
        end
        placeRow(row, frame, preserveFade)
        renderRow(row, w, h, text, width, segments)
    end
end

local function animateRows()
    local now, cfg = hs.timer.secondsSinceEpoch(), M.config
    for i = #rows, 1, -1 do
        local row = rows[i]
        local progress = fadeProgress(row, now)
        if progress >= 1 then
            dropRow(i)
        elseif row.y then -- unplaced while no screen was available
            row.canvas:alpha(1 - progress)
            local t = math.min(1, (now - row.moveStarted) / math.max(cfg.moveDuration, 0.001))
            row.y = row.fromY + (row.targetY - row.fromY) * (1 - (1 - t) * (1 - t))
            -- Fading rows drift upward, accelerating as they go.
            row.floatOffset = cfg.floatDistance * progress * progress
            row.canvas:frame({ x = row.x, y = row.y - row.floatOffset, w = row.w, h = row.h })
        end
    end
    if #rows == 0 and animationTimer then animationTimer:stop(); animationTimer = nil end
end

local function show(text, mouseButton, row, kind, repeatCount, marks)
    if not active then return end
    if not row then
        row = { canvas = newOverlayCanvas({ x = 0, y = 0, w = 1, h = 1 }), floatOffset = 0, persistent = kind == "modifiers" }
        rows[#rows + 1] = row
        -- The held-modifier indicator gets a separate slot from the history.
        local limit = math.max(1, M.config.maxRows) + ((modifierRow or kind == "modifiers") and 1 or 0)
        while #rows > limit do dropRow(rows[1] == modifierRow and 2 or 1) end
    end
    row.text, row.mouseButton, row.kind, row.repeatCount, row.marks = text, mouseButton, kind, repeatCount, marks
    row.updatedAt = hs.timer.secondsSinceEpoch()
    row.fadeFrom = row.updatedAt
    row.canvas:alpha(1)
    layoutRows()
    if not animationTimer then animationTimer = hs.timer.doEvery(1 / 30, animateRows) end
    return row
end

local function isProtectedInput()
    if hs.eventtap.isSecureInputEnabled() then return true end
    local app = hs.application.frontmostApplication()
    if not app then return true end
    -- Bound each AX request so an unresponsive app cannot stall typing.
    local appElement = hs.axuielement.applicationElement(app)
    if not appElement or not appElement:setTimeout(0.03) then return true end
    local field, err = appElement:attributeValue("AXFocusedUIElement")
    local subrole
    if field then
        if not field:setTimeout(0.03) then return true end
        subrole, err = field:attributeValue("AXSubrole")
    end
    -- Many ordinary controls have no subrole. Retry communication failures
    -- with the overlay paused. Never request the field's value.
    return subrole == "AXSecureTextField" or (err ~= nil and err ~= "Attribute is not supported by target")
end

local function refreshPrivacy(trackTarget)
    local paused = isProtectedInput()
    if paused ~= inputPaused then
        inputPaused = paused
        inputGeneration = inputGeneration + 1
        if paused then
            currentTextRow, lastRepeatRow, modifiersSuppressed = nil, nil, false
            -- The release event may never arrive. Let the last held-modifier
            -- bubble expire just like any other pre-existing history row.
            if modifierRow then
                modifierRow.persistent = false
                modifierRow.fadeFrom = hs.timer.secondsSinceEpoch()
                modifierRow = nil
            end
            layoutRows(true)
        else
            dismissPrivacyNotice()
            if #rows > 0 then layoutRows(true) end
        end
    elseif paused and trackTarget then
        layoutRows(true)
    end
    return paused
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
    local mode, names = M.config.modifierSides, M.config.sideMarks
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
        if row == modifierRow then dropRow(i); break end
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
    if active and tap then
        refreshPrivacy()
        tap:start()
        -- Secure Input can stop all keyboard events, even on entry and exit.
        if not privacyTimer then privacyTimer = hs.timer.doEvery(0.25, function() refreshPrivacy(true) end) end
    else
        if tap then tap:stop() end
        if privacyTimer then privacyTimer:stop(); privacyTimer = nil end
        inputGeneration = inputGeneration + 1
        inputPaused = false
        dismissPrivacyNotice()
        clearRows()
    end
end

local function showToggleStatus()
    local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
    if not screen then return end
    local bounds = screen:fullFrame()
    local w, h = 220, 68
    local frame = { x = bounds.x + (bounds.w - w) / 2, y = bounds.y + (bounds.h - h) / 2, w = w, h = h }
    if statusTimer then statusTimer:stop(); statusTimer = nil end
    if statusFadeTimer then statusFadeTimer:stop(); statusFadeTimer = nil end
    statusCanvas = statusCanvas or newOverlayCanvas(frame)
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
        if not active then return false end
        local kind = event:getType()
        if kind == types.flagsChanged and not M.config.showModifiers then return false end
        if kind ~= types.keyDown and kind ~= types.flagsChanged and not M.config.types.mouse then return false end
        if refreshPrivacy() then return false end
        local generation = inputGeneration
        hs.timer.doAfter(0, function()
            if generation ~= inputGeneration or not active or refreshPrivacy() then return end
            if kind == types.keyDown then
                processKey(event)
            elseif kind == types.flagsChanged then
                handleModifiers(event:getFlags(), event:rawFlags())
            else
                local button = "left"
                if kind == types.rightMouseDown then button = "right"
                elseif kind == types.otherMouseDown then
                    button = event:getProperty(hs.eventtap.event.properties.mouseEventButtonNumber) == 2 and "middle" or "other"
                end
                currentTextRow, lastRepeatRow = nil, nil
                show(nil, button)
            end
        end)
        return false
    end)
    local hotkey = M.config.hotkey
    if hotkey then binding = hs.hotkey.bind(hotkey.mods, hotkey.key, M.toggle) end
    M.setEnabled(M.config.enabled)
    watchdog = hs.timer.doEvery(5, function() if active and tap and not tap:isEnabled() then tap:start() end end)
end
return M
