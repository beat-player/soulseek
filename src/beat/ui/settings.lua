-- The Soulseek card on the Plugins page: the account the service signs in with, and the file types
-- a search shows folders of and the folder dialog ticks. There is no Save button: every keystroke
-- is a settings message, and the service signs in again once the typing settles.
local wonderland = require("wonderland")
local ui = require("beat-ui")

local types = require("beat-soulseek.beat.ui.types")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

---@class beat.SoulseekSettings
---@field username string
---@field password string
---@field types table<string, boolean> # The file types allowed, by label

local settings = {}

--- The UI context the card is drawn in: the context of the window the Plugins page is on.
---@param app beat.App
---@return beat.ui.Context
local function uiContext(app)
	return app:ui(app.window --[[@as wonderland.RenderWindow]])
end

--- The values the settings service fills in before the listener's own are added. No account: the
--- service stays signed out until one is entered.
---@type beat.SoulseekSettings
settings.defaults = { username = "", password = "", types = types.DEFAULTS }

---@param ctx beat.ui.Context
---@return number labelHeight
---@return number fieldHeight
---@return number hintHeight
---@return number gap
local function metrics(ctx)
	return ctx:px(14), ctx:px(34), ctx:px(16), ctx:px(6)
end

--- The card's height: a label and a field for each of the name and the password, a hint, then the
--- label, grid and hint of the file types, with the gaps between them.
---@param app beat.App
---@param settingsCtx beat.PluginSettingsContext
---@return number
function settings.height(app, settingsCtx)
	local ctx = uiContext(app)
	local labelHeight, fieldHeight, hintHeight, gap = metrics(ctx)
	return labelHeight * 3 + fieldHeight * 2 + hintHeight * 2 + types.gridHeight(ctx, settingsCtx.width) + gap * 7
end

---@param app beat.App
---@param settingsCtx beat.PluginSettingsContext
---@return wonderland.Element
function settings.view(app, settingsCtx)
	local ctx = uiContext(app)
	local values = settingsCtx.values --[[@as beat.SoulseekSettings]]
	local width = settingsCtx.width
	local labelHeight, fieldHeight, hintHeight, gap = metrics(ctx)

	---@param value string
	---@return wonderland.Element
	local function label(value)
		return text(value):style(ctx:s():w(width):h(labelHeight):text(ctx:type("xs")):weight("bold"):fg(ctx:color("muted")))
	end

	---@param value string
	---@return wonderland.Element
	local function hint(value)
		return text(value):style(ctx:s():w(width):h(hintHeight):text(ctx:type("xs")):fg(ctx:color("faint")):ellipsis())
	end

	---@param key "username"|"password"
	---@param placeholder string
	---@return wonderland.Element
	local function field(key, placeholder)
		local stored = values[key]
		return ui.field(
			ctx,
			{
				name = "soulseek:settings-" .. key,
				value = type(stored) == "string" and stored or "",
				width = width,
				height = fieldHeight,
				placeholder = placeholder,
				oninput = value -> settingsCtx.set(key, value),
				onsubmit = function() end
			}
		)
	end

	return div()
		:style(sty():column():w(width):h(settings.height(app, settingsCtx)):gap(gap))
		:children(
			{
				label("Username"),
				field("username", "Your Soulseek username"),
				label("Password"),
				field("password", "Your Soulseek password"),
				hint("Soulseek signs in again a moment after either changes."),
				label("File types"),
				types.grid(ctx, width, types.allowed(values), nil, "soulseek:fileType"),
				hint("Searches show only folders holding one of these; the folder dialog ticks their files.")
			}
		)
end

return settings
