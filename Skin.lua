-- CrawlXP look (dev78): our own panels, buttons, icons and fonts, from the promo video.
-- Dark purple panels with a lilac edge, a gold title, turquoise ticks. Loaded before Core.lua; Core calls these
-- through ns.Skin so its main chunk gains no new locals (it is at Lua's 200-local limit).
local ADDON, ns = ...
local Skin = {}
ns.Skin = Skin

local PATH = "Interface\\AddOns\\" .. (ADDON or "CrawlXP") .. "\\"
Skin.PATH = PATH

-- colours (r, g, b) 0..1
local function C(hex) return { tonumber(hex:sub(1, 2), 16) / 255, tonumber(hex:sub(3, 4), 16) / 255, tonumber(hex:sub(5, 6), 16) / 255 } end
Skin.color = {
  gold = C("ffd25e"), goldDim = C("b99a4e"), text = C("efe9f7"), sub = C("b9b1cc"), lilac = C("c9a8ff"),
  turq = C("7ff3e2"), turqDeep = C("5ef0dc"), line = C("3b3350"), orange = C("ff9a3c"),
}
Skin.hex = { gold = "ffd25e", text = "efe9f7", sub = "b9b1cc", lilac = "c9a8ff", turq = "7ff3e2", orange = "ff9a3c" }

----------------------------------------------------------------------
-- Fonts: DM Sans and Archivo Black (SIL Open Font License, see Fonts/), only for clients in a Latin-script
-- language; others keep the game's fonts so names in their alphabet still show.
----------------------------------------------------------------------
local LATIN = { enUS = 1, enGB = 1, deDE = 1, frFR = 1, esES = 1, esMX = 1, itIT = 1, ptBR = 1, ptPT = 1 }
local function UseOwnFonts()
  if Skin.ownFonts == nil then
    local loc = GetLocale and GetLocale() or "enUS"
    Skin.ownFonts = LATIN[loc] and true or false
  end
  return Skin.ownFonts
end
Skin.UseOwnFonts = UseOwnFonts

local FONTS = {
  title = { "ArchivoBlack-Regular.ttf", 15, "GameFontNormalLarge" },
  big = { "ArchivoBlack-Regular.ttf", 18, "GameFontNormalHuge" },
  head = { "DMSans-Bold.ttf", 13, "GameFontNormal" },
  section = { "DMSans-Bold.ttf", 11, "GameFontNormalSmall" },
  entry = { "DMSans-Bold.ttf", 12.5, "GameFontNormal" },
  body = { "DMSans-Regular.ttf", 12, "GameFontHighlight" },
  small = { "DMSans-Regular.ttf", 11, "GameFontHighlightSmall" },
  button = { "DMSans-Bold.ttf", 11.5, "GameFontNormalSmall" },
}
Skin.FONTS = FONTS

-- fs: a FontString (or EditBox); kind: a key of FONTS; size: optional override
function Skin.Font(fs, kind, size)
  local f = FONTS[kind] or FONTS.body
  local ok = false
  if UseOwnFonts() and fs.SetFont then
    local r = fs:SetFont(PATH .. "Fonts\\" .. f[1], size or f[2], "")
    ok = (r ~= false)
  end
  if not ok and _G[f[3]] and fs.SetFontObject then fs:SetFontObject(_G[f[3]]) end
  if fs.SetShadowOffset then fs:SetShadowOffset(1, -1) end
  if fs.SetShadowColor then fs:SetShadowColor(0, 0, 0, 0.85) end
end

function Skin.Color(fs, key, alpha)
  local c = Skin.color[key] or Skin.color.text
  fs:SetTextColor(c[1], c[2], c[3], alpha or 1)
end

----------------------------------------------------------------------
-- Nine-slice panels from Panel.tga (64x512: eight 64x64 cells)
----------------------------------------------------------------------
local CELL = { panel = 0, header = 1, card = 2, button = 3, hover = 4, pressed = 5, input = 6, accent = 7 }
Skin.CELL = CELL
local SRC = 16 -- corner size in the art (px of a 64 px cell)

local function Coords(kind, part)
  local y0 = (CELL[kind] or 0) * 64
  local xs = { 0, SRC, 64 - SRC, 64 }
  local ys = { y0, y0 + SRC, y0 + 64 - SRC, y0 + 64 }
  local col, row = part[1], part[2]
  return xs[col] / 64, xs[col + 1] / 64, ys[row] / 512, ys[row + 1] / 512
end

local PARTS = { { 1, 1 }, { 2, 1 }, { 3, 1 }, { 1, 2 }, { 2, 2 }, { 3, 2 }, { 1, 3 }, { 2, 3 }, { 3, 3 } }

-- Puts a nine-slice of `kind` on `frame`. opts: layer (default BACKGROUND), sub (sublevel), corner (px, 12),
-- inset {l, t, r, b} (how far it reaches outside the frame; default 0). Returns the set; SetPanelKind restyles it.
function Skin.Panel(frame, kind, opts)
  opts = opts or {}
  local layer, sub, cs = opts.layer or "BACKGROUND", opts.sub or -7, opts.corner or 12
  local ins = opts.inset or { 0, 0, 0, 0 }
  local set = { kind = kind }
  for i, p in ipairs(PARTS) do
    local t = frame:CreateTexture(nil, layer, nil, sub)
    t:SetTexture(PATH .. "Panel")
    set[i] = t
  end
  local tl, tm, tr, ml, mm, mr, bl, bm, br = unpack(set)
  tl:SetSize(cs, cs); tr:SetSize(cs, cs); bl:SetSize(cs, cs); br:SetSize(cs, cs)
  tl:SetPoint("TOPLEFT", frame, "TOPLEFT", -ins[1], ins[2])
  tr:SetPoint("TOPRIGHT", frame, "TOPRIGHT", ins[3], ins[2])
  bl:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", -ins[1], -ins[4])
  br:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", ins[3], -ins[4])
  tm:SetPoint("TOPLEFT", tl, "TOPRIGHT"); tm:SetPoint("BOTTOMRIGHT", tr, "BOTTOMLEFT")
  bm:SetPoint("TOPLEFT", bl, "TOPRIGHT"); bm:SetPoint("BOTTOMRIGHT", br, "BOTTOMLEFT")
  ml:SetPoint("TOPLEFT", tl, "BOTTOMLEFT"); ml:SetPoint("BOTTOMRIGHT", bl, "TOPRIGHT")
  mr:SetPoint("TOPLEFT", tr, "BOTTOMLEFT"); mr:SetPoint("BOTTOMRIGHT", br, "TOPRIGHT")
  mm:SetPoint("TOPLEFT", tl, "BOTTOMRIGHT"); mm:SetPoint("BOTTOMRIGHT", br, "TOPLEFT")
  Skin.SetPanelKind(set, kind)
  return set
end

function Skin.SetPanelKind(set, kind)
  set.kind = kind
  for i, p in ipairs(PARTS) do set[i]:SetTexCoord(Coords(kind, p)) end
end

-- dev81: how opaque a panel is, 0..1 of the art's own (about 92%) opacity: 1 = as drawn
function Skin.SetPanelAlpha(set, a)
  a = math.max(0.3, math.min(1, a or 1))
  for i = 1, 9 do set[i]:SetAlpha(a) end
end

-- dev81 (user): background colour presets. The art is the purple; the others multiply it (no full colour picker,
-- so it always stays in our look). Order is the order of the settings buttons.
Skin.TINTS = {
  { key = "purple", name = "Purple", rgb = { 1, 1, 1 } },
  { key = "black", name = "Black", rgb = { 0.67, 0.8, 0.46 } },
  { key = "blue", name = "Dark blue", rgb = { 0.55, 0.93, 1 } },
}
function Skin.SetPanelTint(set, key)
  local rgb = Skin.TINTS[1].rgb
  for _, t in ipairs(Skin.TINTS) do if t.key == key then rgb = t.rgb end end
  for i = 1, 9 do set[i]:SetVertexColor(rgb[1], rgb[2], rgb[3]) end
end

function Skin.ShowPanel(set, show)
  for i = 1, 9 do if show then set[i]:Show() else set[i]:Hide() end end
end

----------------------------------------------------------------------
-- Buttons: our own (no Blizzard template). Hover shows a turquoise edge (HIGHLIGHT layer, so no scripts that
-- Core's own OnEnter/OnLeave would replace), pressed nudges the label.
----------------------------------------------------------------------
function Skin.Button(parent, label, w, h, name, accent)
  local b = CreateFrame("Button", name, parent)
  b:SetSize(w or 80, h or 20)
  b.skin = Skin.Panel(b, accent and "accent" or "button", { corner = 8 })
  b.hover = Skin.Panel(b, "hover", { layer = "HIGHLIGHT", sub = 0, corner = 8 })
  local fs = b:CreateFontString(nil, "OVERLAY")
  Skin.Font(fs, "button")
  fs:SetPoint("CENTER", 0, 0)
  b:SetFontString(fs)
  b.label = fs
  if b.SetPushedTextOffset then b:SetPushedTextOffset(1, -1) end
  Skin.Color(fs, accent and "turq" or "gold")
  if label then b:SetText(label) end
  b:HookScript("OnDisable", function(self) self:SetAlpha(0.5) end)
  b:HookScript("OnEnable", function(self) self:SetAlpha(1) end)
  return b
end

-- a small square close button with a ×
function Skin.CloseButton(parent, onClick)
  local b = Skin.Button(parent, "\195\151", 24, 24) -- ×
  Skin.Font(b.label, "head", 16)
  Skin.Color(b.label, "text")
  b:SetPoint("TOPRIGHT", -8, -8)
  b:SetScript("OnClick", onClick or function(self) self:GetParent():Hide() end)
  return b
end

-- the background of a whole window, reaching `pad` px outside the frame
function Skin.Window(frame, pad)
  pad = pad or 0
  return Skin.Panel(frame, "panel", { corner = 16, sub = -8, inset = { pad, pad, pad, pad } })
end

-- a thin divider line
function Skin.Line(parent, layer)
  local t = parent:CreateTexture(nil, layer or "BORDER")
  local c = Skin.color.line
  t:SetColorTexture(c[1], c[2], c[3], 1)
  t:SetHeight(1)
  return t
end

-- restyle an InputBoxTemplate edit box: hide its art, put our input panel behind it
function Skin.Input(eb)
  for _, r in ipairs({ eb:GetRegions() }) do
    if r.GetObjectType and r:GetObjectType() == "Texture" then r:SetAlpha(0) end
  end
  Skin.Panel(eb, "input", { corner = 8, sub = -6, inset = { 6, 3, 2, 3 } })
  Skin.Font(eb, "body")
  if eb.SetTextColor then local c = Skin.color.text; eb:SetTextColor(c[1], c[2], c[3]) end
end

----------------------------------------------------------------------
-- Step icons from Icons.tga (256x256, 4x4 cells)
----------------------------------------------------------------------
local ICON_ORDER = { "accept", "turnin", "progress", "go", "grind", "loot", "status", "done", "empty", "class", "warn", "group", "grip" }
local ICON = {}
for i, k in ipairs(ICON_ORDER) do ICON[k] = i - 1 end
Skin.ICON = ICON

-- true if `kind` is one of ours (then the texture is set)
function Skin.Icon(tex, kind)
  local i = ICON[kind]
  if not i then return false end
  tex:SetTexture(PATH .. "Icons")
  local col, row = i % 4, math.floor(i / 4)
  tex:SetTexCoord(col / 4, (col + 1) / 4, row / 4, (row + 1) / 4)
  return true
end
