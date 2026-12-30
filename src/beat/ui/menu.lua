-- The right-click menu of a search result: a few actions where the pointer was. beat's own menu
-- only knows the library's albums, tracks and playlists, so a shared file gets this one, drawn the
-- same way. A row sends its message on to the page, and the menu closes behind it.
local wonderland = require("wonderland")
local ui = require("beat-ui")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

---@class beat.SoulseekMenuEntry
---@field title string
---@field icon string? # A glyph name from beat-ui's icon component
---@field message table

---@class beat.SoulseekMenuState
---@field entries beat.SoulseekMenuEntry[]
---@field x number
---@field y number

---@type beat.OverlaySurface
local menu = { light = true }

---@param app beat.App
---@param params { entries: beat.SoulseekMenuEntry[] }
---@return beat.SoulseekMenuState?
function menu.new(app, params)
	local entries = params.entries
	if type(entries) ~= "table" or #entries == 0 then return nil end
	-- A right-click moves the pointer to the press before the message is handled.
	local pointer = app.layoutPlugin ~= nil and app.window ~= nil and app.layoutPlugin:pointer(app.window) or nil
	---@type beat.SoulseekMenuState
	return { entries = entries, x = pointer and pointer.x or 0, y = pointer and pointer.y or 0 }
end

---@param app beat.App
---@param overlay beat.OverlayInstance
---@param window wonderland.RenderWindow
---@return wonderland.Element
function menu.view(app, overlay, window)
	local state = overlay.state --[[@as beat.SoulseekMenuState]]
	local ctx = app:ui(window)
	local width = ctx:px(200)
	local rowHeight, pad, gap = ctx:px(34), ctx:px(8), ctx:px(2)
	local rowPad, iconSize, iconGap = ctx:px(12), ctx:px(16), ctx:px(10)
	local count = #state.entries
	local height = pad * 2 + rowHeight * count + gap * (count - 1)
	local margin = ctx:px(8)
	local x = math.max(margin, math.min(state.x, window.width - width - margin))
	local y = math.max(margin, math.min(state.y, window.height - height - margin))
	local labelWidth = width - pad * 2 - rowPad * 2 - iconSize - iconGap

	local rows = {}
	for at, entry in ipairs(state.entries) do
		local glyph = div():style(sty():size(iconSize, iconSize):row():align("center"):justify("center"))
		if entry.icon ~= nil then
			glyph = glyph:children({ ui.icon(ctx, { name = entry.icon, size = iconSize, colour = ctx:color("muted") }) })
		end
		rows[at] = ui.listRow(
			ctx,
			{
				height = rowHeight,
				padding = rowPad,
				gap = iconGap,
				onClick = entry.message,
				children = {
					glyph,
					text(entry.title):style(ctx:s():w(labelWidth):text(ctx:type("sm")):fg(ctx:color("text")):ellipsis())
				}
			}
		)
	end

	local panel = div()
		:style(
			sty()
				:w(width):h(height):column():pad(pad - ctx:stroke()):gap(gap):radius(ctx:radius("md")):bg(ctx:color("menu"))
				:border(ctx:stroke(), ctx:color("border")):shadow(0, ctx:px(12), ctx:px(30), "#00000080")
		):onClick({ type = "keep" }):children(rows)

	return div()
		:style(sty():fill():offset(0, 0):z(120))
		:blockPointer():onClick({ type = "dismiss" })
		:children({ div():style(sty():w(width):h(height):offset(x, y)):children({ panel }) })
end

return menu
