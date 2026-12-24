-- SPKeyboard: tells the iPhone and iPad shim which of the game's text boxes has the keyboard's focus,
-- and where it is, so the on-screen keyboard comes up when a box gains focus (on an iPhone, zoomed onto
-- it) and goes away when it loses it. The game gives the shim no sign of a box's focus (its view answers
-- the Mac text-input protocol the same however its boxes are used), and an addon has no channel out of
-- the game but pixels, so this sends it the way SPHover sends its rects: SPHover.lua has the strip's
-- format, which this shares but for the frame's second byte, 'K' rather than 'W', and a message of at
-- most one rect, the focused box's (none when no box has focus), then with a box focused, a count of the
-- UI's SetFocus calls on edit boxes: choosing Say again with chat already open focuses the same box, and
-- the new count is what tells the shim to bring back a keyboard closed with Done.
--
-- Only in game: addons don't run on the login and character screens, where the edit menu's Keyboard
-- brings the keyboard up instead (shims/appkit/spkeyboard.m). Nothing about the box's text goes out:
-- only where the box is, which doesn't change as it's typed in.

local N_BLOCKS = 320
local FRAME_BYTES = 120  -- N_BLOCKS * 3 / 8
local PAYLOAD_BYTES = FRAME_BYTES - 7
local STRIP_PIXELS = 3
local EMPTY_MSG = string.char(0, 0)
local POW2 = { 128, 64, 32, 16, 8, 4, 2, 1 }

local floor, max, min = math.floor, math.max, math.min

local strip = CreateFrame("Frame", "SPKeyboardStrip", UIParent)
strip:SetFrameStrata("TOOLTIP")
strip:SetFrameLevel(9000)
strip:EnableMouse(false)
strip:SetPoint("BOTTOMLEFT")
strip:SetPoint("BOTTOMRIGHT")

local blocks = {}
local blockColors = {}
for i = 1, N_BLOCKS do
    local t = strip:CreateTexture(nil, "OVERLAY")
    t:SetColorTexture(0, 0, 0, 1)
    blocks[i] = t
    blockColors[i] = 0
end

local laidOutWidth, laidOutHeight
local layoutElapsed = 0
local function layout()
    local _, physH = GetPhysicalScreenSize()
    if not physH or physH <= 0 then return end
    local scale = UIParent:GetEffectiveScale()
    if not scale or scale <= 0 then return end
    local width = strip:GetWidth()
    if not width or width <= 0 then return end
    local height = STRIP_PIXELS * 768 / physH / scale
    if width == laidOutWidth and height == laidOutHeight then return end
    laidOutWidth, laidOutHeight = width, height
    strip:SetHeight(height)
    for i = 1, N_BLOCKS do
        local t = blocks[i]
        t:ClearAllPoints()
        t:SetPoint("BOTTOMLEFT", strip, "BOTTOMLEFT", width * (i - 1) / N_BLOCKS, 0)
        t:SetSize(width / N_BLOCKS, height)
    end
end

layout()
if strip.RegisterEvent then
    strip:RegisterEvent("DISPLAY_SIZE_CHANGED")
    strip:RegisterEvent("UI_SCALE_CHANGED")
    strip:SetScript("OnEvent", layout)
end

-- Every edit box's SetFocus, through the method table they share, taken from the chat box (a new edit
-- box would take the focus itself: they focus on show by default). A hook runs after the call and taints
-- nothing. A client without one leaves the count at 0: only a change of box then reopens the keyboard.
local focusCalls = 0
local sample = ChatFrame1EditBox or (ChatFrame1 and ChatFrame1.editBox)
local editBoxMethods = sample and getmetatable(sample)
editBoxMethods = editBoxMethods and editBoxMethods.__index
if type(editBoxMethods) == "table" and editBoxMethods.SetFocus then
    hooksecurefunc(editBoxMethods, "SetFocus", function() focusCalls = (focusCalls + 1) % 256 end)
end

local function quantize(v)
    return floor(max(0, min(1, v)) * 4095 + 0.5)
end

-- The message: no rects, or the focused box's, in screen fractions (origin bottom left). A forbidden or
-- hidden box (a secure frame's) can't be measured, so it's reported as none.
local function scanFocused(f)
    if (f.IsForbidden and f:IsForbidden()) or not f:IsVisible() then return EMPTY_MSG end
    local l, b, w, h = f:GetRect()
    if not l then return EMPTY_MSG end
    local sw = UIParent:GetWidth() * UIParent:GetEffectiveScale()
    local sh = UIParent:GetHeight() * UIParent:GetEffectiveScale()
    local s = f:GetEffectiveScale()
    l, b = max(l * s, 0), max(b * s, 0)
    local r, t = min(l + w * s, sw), min(b + h * s, sh)
    if r <= l or t <= b then return EMPTY_MSG end
    local x, y = quantize(l / sw), quantize(b / sh)
    local qw, qh = quantize((r - l) / sw), quantize((t - b) / sh)
    return string.char(0, 1, floor(x / 16), x % 16 * 16 + floor(y / 256), y % 256,
                       floor(qw / 16), qw % 16 * 16 + floor(qh / 256), qh % 256, focusCalls)
end

-- ---- sending (as SPHover.lua's)

local message, seq, chunks, chunkIndex = nil, 0, {}, 0

local function fletcher16(bytes, n)
    local s1, s2 = 0, 0
    for i = 1, n do
        s1 = (s1 + bytes[i]) % 255
        s2 = (s2 + s1) % 255
    end
    return s2, s1
end

local function buildChunks(msg)
    chunks = {}
    local count = max(1, math.ceil(#msg / PAYLOAD_BYTES))
    for c = 1, count do
        local bytes = { 86, 75, seq, c - 1, count }  -- 'V' 'K'
        local part = msg:sub((c - 1) * PAYLOAD_BYTES + 1, c * PAYLOAD_BYTES)
        for i = 1, PAYLOAD_BYTES do
            bytes[5 + i] = part:byte(i) or 0
        end
        bytes[FRAME_BYTES - 1], bytes[FRAME_BYTES] = fletcher16(bytes, FRAME_BYTES - 2)
        chunks[c] = bytes
    end
    chunkIndex = 0
end

local function showChunk(bytes)
    local bit = 0  -- index into the frame's bits, most significant first
    for i = 1, N_BLOCKS do
        local b1 = bit
        local r = floor(bytes[floor(b1 / 8) + 1] / POW2[(b1 % 8) + 1]) % 2
        local b2 = b1 + 1
        local g = floor(bytes[floor(b2 / 8) + 1] / POW2[(b2 % 8) + 1]) % 2
        local b3 = b1 + 2
        local b = floor(bytes[floor(b3 / 8) + 1] / POW2[(b3 % 8) + 1]) % 2
        bit = b1 + 3
        local packed = r * 4 + g * 2 + b
        if blockColors[i] ~= packed then
            blockColors[i] = packed
            blocks[i]:SetColorTexture(r, g, b, 1)
        end
    end
end

-- Every frame: unfocused gameplay fast-paths with zero pcall, zero string allocations, and zero
-- geometry queries; layout updates immediately on events and re-checks at 4 Hz (and until first
-- non-zero layout) so a stale/zero load-time UI scale always self-heals without waiting for an event.
strip:SetScript("OnUpdate", function(_, elapsed)
    layoutElapsed = layoutElapsed + (elapsed or 0)
    if not laidOutWidth or layoutElapsed >= 0.25 then
        layoutElapsed = 0
        layout()
    end
    local f = GetCurrentKeyBoardFocus and GetCurrentKeyBoardFocus()
    local ok, msg
    if not f then
        ok, msg = true, EMPTY_MSG
    else
        ok, msg = pcall(scanFocused, f)
    end
    if ok and msg ~= message then
        message = msg
        seq = (seq + 1) % 256
        buildChunks(msg)
    end
    if #chunks > 1 or chunkIndex == 0 then
        chunkIndex = chunkIndex % #chunks + 1
        showChunk(chunks[chunkIndex])
    end
end)
