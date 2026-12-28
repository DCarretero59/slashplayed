-- Tests how SPKeyboard.lua draws its strip: the pixels have to be those of one opaque texture a block, whatever
-- the world draws behind them, and it has to draw them with a handful of textures. A mock UI goes through what
-- happens to a text box in play (focus, another box, the same box again, a box that moves or grows, a hidden UI,
-- a loading screen, a reload), at the iPads' and iPhones' resolutions, some odd ones, several UI scales, and with
-- the UI partly faded. Each frame's strip is drawn pixel by pixel over a noisy scene and compared with a
-- reference made here from the wire format (SPHover.lua has it), not from the addon's code.
-- Lua 5.1 code; run with any Lua (test.sh). Usage: lua spkeyboard.lua <path to SPKeyboard.lua> [<file>]
-- With a file, every frame's pixels and texture count go to it, to compare two versions of the addon.

local floor, max, min = math.floor, math.max, math.min
local N, FRAME_BYTES, ROWS = 320, 120, 3
local path, dump = arg[1], arg[2] and assert(io.open(arg[2], "w"))

-- ---- the mock UI

local ui        -- { physW, physH, scale, alpha, shown }
local focus     -- the box with the keyboard's focus
local strip     -- the addon's frame
local editBoxes -- the edit boxes' shared methods, as the game's metatable has them

local function unitsWide() return ui.physW * 768 / ui.physH / ui.scale end
local function pixelsPerUnit() return ui.physH / 768 * ui.scale end

local Texture = {}
Texture.__index = Texture
function Texture:SetColorTexture(r, g, b, a) self.r, self.g, self.b, self.a = r, g, b, a end
function Texture:ClearAllPoints() self.x = nil end
function Texture:SetPoint(point, to, toPoint, x, y)
    assert(point == "BOTTOMLEFT" and to == strip and toPoint == "BOTTOMLEFT" and y == 0)
    self.x = x
end
function Texture:SetSize(w, h) self.w, self.h = w, h end
function Texture:Show() self.shown = true end
function Texture:Hide() self.shown = false end

function CreateFrame()
    local f = { textures = {}, scripts = {} }
    for _, name in ipairs({ "SetFrameStrata", "SetFrameLevel", "EnableMouse", "SetPoint", "RegisterEvent" }) do
        f[name] = function() end
    end
    -- The game's rule: a frame anchored by its bottom corners alone has no rect until it's given a height, so
    -- its width reads 0 and nothing anchored in it is drawn.
    function f:SetHeight(h) self.h = h end
    function f:GetWidth() return self.h and unitsWide() or 0 end
    function f:SetScript(name, fn) self.scripts[name] = fn end
    function f:CreateTexture()
        local t = setmetatable({ shown = true }, Texture)
        self.textures[#self.textures + 1] = t
        return t
    end
    strip = f
    return f
end
UIParent = {
    GetEffectiveScale = function() return ui.scale end,
    GetWidth = unitsWide,
    GetHeight = function() return 768 / ui.scale end,
}
function GetPhysicalScreenSize() return ui.physW, ui.physH end
function GetCurrentKeyBoardFocus() return focus end
function hooksecurefunc(t, name, fn)
    local orig = t[name]
    t[name] = function(...) orig(...); fn(...) end
end

-- rect: x, y, w, h in 4095ths of the screen (the wire's own steps), origin bottom left.
local function newBox(rect)
    return setmetatable({ rect = rect, visible = true }, editBoxes)
end
local function load()
    editBoxes = { SetFocus = function(self) focus = self end, IsVisible = function(self) return self.visible end,
                  GetEffectiveScale = function() return ui.scale end }
    editBoxes.__index = editBoxes
    function editBoxes:GetRect()
        local w, h = unitsWide(), 768 / ui.scale
        local r = self.rect
        return r[1] / 4095 * w, r[2] / 4095 * h, r[3] / 4095 * w, r[4] / 4095 * h
    end
    focus = nil
    ChatFrame1EditBox = newBox({ 41, 205, 1229, 123 })
    dofile(path)
end

-- ---- what the strip has to say: each block's color for a message

local function referenceBlocks(seq, box, calls)
    local bytes = { 86, 75, seq, 0, 1, 0, 0 }
    if box then
        local q = box.rect
        bytes[7] = 1
        bytes[8], bytes[9], bytes[10] = floor(q[1] / 16), q[1] % 16 * 16 + floor(q[2] / 256), q[2] % 256
        bytes[11], bytes[12], bytes[13] = floor(q[3] / 16), q[3] % 16 * 16 + floor(q[4] / 256), q[4] % 256
        bytes[14] = calls
    end
    local s1, s2 = 0, 0
    for i = 1, FRAME_BYTES - 2 do
        bytes[i] = bytes[i] or 0
        s1 = (s1 + bytes[i]) % 255
        s2 = (s2 + s1) % 255
    end
    bytes[FRAME_BYTES - 1], bytes[FRAME_BYTES] = s2, s1
    local bits = {}
    for _, byte in ipairs(bytes) do
        for p = 7, 0, -1 do bits[#bits + 1] = floor(byte / 2 ^ p) % 2 end
    end
    local quads, w = {}, unitsWide()
    for i = 0, N - 1 do
        quads[i + 1] = { shown = true, x = w * i / N, w = w / N, h = ROWS / pixelsPerUnit(),
                         r = bits[i * 3 + 1], g = bits[i * 3 + 2], b = bits[i * 3 + 3], a = 1 }
    end
    return quads
end

-- ---- drawing

-- A repeatable noise for the world behind the strip: any level, any channel.
local function scene(x, row, channel, frame)
    return ((x * 7919 + row * 104729 + channel * 1299709 + frame * 15485863) % 251) / 250
end

-- The bottom rows and one more, as "r g b" values: each quad covers the pixels whose centers it holds, blended
-- at the UI's alpha, in order. A GPU puts corners on a 1/256 pixel grid. snap: "edges" puts them on whole pixels, as the
-- game's own snapping may; "size" rounds the position and the size apart, so neighbors can gap or overlap by one.
local function draw(quads, frame, snap)
    local out, k, W = {}, pixelsPerUnit(), ui.physW
    for row = 0, ROWS do
        for x = 0, W - 1 do
            for c = 1, 3 do out[(row * W + x) * 3 + c] = scene(x, row, c, frame) end
        end
    end
    if not ui.shown then return out end
    local grid = snap and 1 or 256
    local function round(v) return floor(v * grid + 0.5) / grid end
    for _, t in ipairs(quads) do
        if t.shown and t.x and t.w then
            local left = round(t.x * k)
            local right = snap == "size" and left + round(t.w * k) or round((t.x + t.w) * k)
            local top = round(t.h * k)
            local alpha, color = ui.alpha * t.a, { t.r, t.g, t.b }
            for row = 0, ROWS do
                if row + 0.5 < top then
                    for x = max(0, math.ceil(left - 0.5)), min(W - 1, math.ceil(right - 0.5) - 1) do
                        for c = 1, 3 do
                            local at = (row * W + x) * 3 + c
                            out[at] = color[c] * alpha + out[at] * (1 - alpha)
                        end
                    end
                end
            end
        end
    end
    return out
end

local frameCount, checked, most = 0, 0, { idle = 0, focused = 0 }

-- One game frame: the addon's OnUpdate if the UI is up, then the strip's pixels against the reference's.
local function frame(what, seq, box, calls, elapsed)
    frameCount = frameCount + 1
    if ui.shown then strip.scripts.OnUpdate(strip, elapsed or 1 / 60) end
    local drawn = 0
    for _, t in ipairs(strip.textures) do
        if ui.shown and t.shown then drawn = drawn + 1 end
    end
    local textures = strip.h and strip.textures or {}
    local got = draw(textures, frameCount)
    if dump then dump:write(what, " ", drawn, " ", table.concat(got, " "), "\n") end
    if not seq then return end
    local kind = box and "focused" or "idle"
    most[kind] = max(most[kind], drawn)
    local reference = referenceBlocks(seq, box, calls)
    local function fail(how, at)
        error(string.format("%s, %dx%d at scale %g, alpha %g: %s at pixel %d, row %d", what, ui.physW, ui.physH,
                            ui.scale, ui.alpha, how, floor((at - 1) / 3) % ui.physW, floor((at - 1) / 3 / ui.physW)), 0)
    end
    local want = draw(reference, frameCount)
    for at = 1, #want do
        if got[at] ~= want[at] then fail("the strip's pixels differ", at) end
        if ui.shown and ui.alpha == 1 and at <= ROWS * ui.physW * 3 and got[at] % 1 ~= 0 then
            fail("the scene shows through", at)
        end
    end
    checked = checked + 1
    -- Where the shim samples (sphover.m), however the game rounds to pixels.
    for _, snap in ipairs({ "edges", "size" }) do
        got, want = draw(textures, frameCount, snap), draw(reference, frameCount, snap)
        for i = 0, N - 1 do
            local x = floor((i + 0.5) * ui.physW / N)
            for c = 1, 3 do
                if got[x * 3 + c] ~= want[x * 3 + c] then fail("snapped to " .. snap .. ", a block differs", x * 3 + c) end
            end
        end
    end
end

-- ---- play

local function play(physW, physH, scale, alpha)
    ui = { physW = physW, physH = physH, scale = scale, alpha = alpha, shown = true }
    load()
    frame("no focus, first frame", 1)
    frame("no focus", 1)
    local say, search = ChatFrame1EditBox, newBox({ 1638, 2457, 819, 102 })
    say:SetFocus()
    frame("focus", 2, say, 1)
    frame("focus kept", 2, say, 1)
    say:SetFocus()
    frame("the same box focused again", 3, say, 2)
    search:SetFocus()
    frame("another box", 4, search, 3)
    search.rect = { 1680, 2457, 819, 102 }
    frame("the box moved", 5, search, 3)
    search.rect = { 1680, 2252, 819, 307 }
    frame("the box grew", 6, search, 3)
    search.visible = false
    frame("the box hidden", 7)
    search.visible = true
    frame("the box back", 8, search, 3)
    focus = nil
    frame("focus lost", 9)
    ui.shown = false  -- Alt-Z, or a loading screen: nothing of the UI is drawn, and nothing runs
    frame("hidden UI", 9)
    say:SetFocus()
    frame("focus under a hidden UI", 9, say, 4)
    ui.shown = true
    frame("first frame of the UI back", 10, say, 4)
    ui.shown = false
    frame("hidden again", 10, say, 4)
    ui.shown = true
    focus = nil
    frame("first frame after a loading screen", 11)
    ui.scale = scale * 0.8
    strip.scripts.OnEvent(strip, "UI_SCALE_CHANGED")
    frame("first frame of another UI scale", 11)
    say:SetFocus()
    ui.scale = scale
    frame("a scale changed with no event, before the next check")  -- the old layout: compared in the dump only
    frame("a scale changed with no event", 12, say, 5, 0.25)
    load()  -- /reload: a new Lua state
    frame("first frame after a reload", 1)
    ChatFrame1EditBox:SetFocus()
    frame("focus after a reload", 2, ChatFrame1EditBox, 1)
end

for _, size in ipairs({ { 1194, 834 }, { 2388, 1668 }, { 1902, 1338 }, { 2868, 1320 }, { 1334, 750 },
                        { 1200, 800 }, { 1023, 767 }, { 641, 479 }, { 321, 200 } }) do
    play(size[1], size[2], 1, 1)
end
for _, scale in ipairs({ 0.64, 0.7111, 0.9, 1.15 }) do play(1194, 834, scale, 1) end
for _, alpha in ipairs({ 0.9, 0.5, 0.3, 0.05 }) do play(1194, 834, 0.9, alpha) end

-- Every seq there is, and a box for each of them.
ui = { physW = 1194, physH = 834, scale = 0.9, alpha = 1, shown = true }
load()
frame("seq", 1)
for i = 1, 129 do
    local box = newBox({ i * 15, (130 - i) * 15, i * 10, i * 4 })
    box:SetFocus()
    frame("seq", (2 * i) % 256, box, i)
    focus = nil
    frame("seq", (2 * i + 1) % 256)
end

if dump then dump:close() end
print(string.format("%d frames' pixels right; textures drawn: at most %d with no focus, %d with it",
                    checked, most.idle, most.focused))
if most.idle > 16 or most.focused > 48 then
    error("SPKeyboard draws too many textures for its strip", 0)
end
print("ok: SPKeyboard's strip")
